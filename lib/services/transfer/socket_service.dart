import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flashbyte/app/app_settings.dart';
import 'package:flashbyte/services/transfer/file_transfer_isolate.dart';

typedef IsolateMessage = Map<String, dynamic>;

class SocketStartupCancelled implements Exception {
  const SocketStartupCancelled();

  @override
  String toString() => 'Socket startup was cancelled.';
}

class SocketService {
  SocketService._privateConstructor();
  static final SocketService instance = SocketService._privateConstructor();

  Isolate? _receiverIsolate;
  SendPort? _toIsolateSendPort;

  ReceivePort? _uiReceivePort = ReceivePort();
  StreamSubscription? _streamSubscription;
  bool _disconnectRequested = false;
  int _connectionGeneration = 0;
  Completer<void>? _disconnectCompleter;
  Completer<void>? _outgoingOfferCancelCompleter;
  Future<void> _lifecycleOperation = Future.value();

  /// 销毁接收隔离区前等待它回执 `shutdown_done` 的挂起点，按 token 对应。
  final Map<int, Completer<void>> _shutdownWaiters = {};
  int _shutdownToken = 0;

  final _messageStreamController = StreamController<IsolateMessage>.broadcast();
  final _connectionStatusController = StreamController<bool>.broadcast();
  final Map<String, IsolateMessage> _transferStartMessages = {};
  final Map<String, IsolateMessage> _transferLatestMessages = {};
  IsolateMessage? _connectedPeerInfo;
  Stream<IsolateMessage> get messageStream => _messageStreamController.stream;
  Stream<bool> get connectionStatusStream => _connectionStatusController.stream;
  bool get isRunning => _receiverIsolate != null;
  bool get isHosting => _hostIsListening;
  bool get hasEstablishedConnection => _hasEstablishedConnection;
  /// Whether the current isolate is a client session (this device is sending).
  ///
  /// The file-selection page uses this to avoid starting a receive host while
  /// a sender session is being reconnected.
  bool get isClientMode => _isClientMode;
  IsolateMessage? get connectedPeerInfo => _connectedPeerInfo == null
      ? null
      : Map<String, dynamic>.from(_connectedPeerInfo!);

  /// Waits briefly for the receiver's peer_info handshake before the sender
  /// decides whether the approval page is needed.
  Future<IsolateMessage?> waitForPeerInfo({
    Duration timeout = const Duration(milliseconds: 600),
  }) async {
    final current = connectedPeerInfo;
    if (current != null) {
      return current;
    }
    try {
      final message = await messageStream
          .firstWhere((entry) => entry['status'] == 'peer_info')
          .timeout(timeout);
      return Map<String, dynamic>.from(message);
    } on TimeoutException {
      return connectedPeerInfo;
    }
  }

  bool _hasEstablishedConnection = false;
  bool _hostIsListening = false;
  bool _isClientMode = false;

  Future<void> startHost(
    String host, {
    int port = 8050,
  }) async {
    await _runLifecycleOperation(
      () => _startIsolate(mode: 'host', host: host, port: port),
    );
  }

  Future<void> connectToHost(
    String host, {
    int port = 8050,
  }) async {
    await _runLifecycleOperation(
      () => _startIsolate(mode: 'client', host: host, port: port),
    );
  }

  Future<T> _runLifecycleOperation<T>(Future<T> Function() operation) async {
    final previousOperation = _lifecycleOperation;
    final operationCompleter = Completer<void>();
    _lifecycleOperation = operationCompleter.future;

    try {
      try {
        await previousOperation;
      } catch (_) {
        // A failed previous startup should not poison the next lifecycle action.
      }

      return await operation();
    } finally {
      if (!operationCompleter.isCompleted) {
        operationCompleter.complete();
      }
    }
  }

  Future<void> _startIsolate({
    required String mode,
    String? host,
    required int port,
  }) async {
    if (mode == 'client') {
      // A reconnect must not send the graceful "transfer_cancelled"
      // disconnect: the receiver would discard the partial file that this
      // reconnect is about to resume. Closing the socket is enough; the
      // receiver's onDone path keeps the partial.
      stopConnection();
    } else {
      await _stopConnectionGracefully();
    }
    final generation = _connectionGeneration;
    _isClientMode = mode == 'client';
    _disconnectRequested = false;
    _transferStartMessages.clear();
    _transferLatestMessages.clear();
    _connectedPeerInfo = null;
    _setConnectionEstablished(false);

    final downloadDirectory = await AppSettings.getDownloadDirectory();
    final deviceName = await AppSettings.getDeviceName();
    final autoReceive = await AppSettings.getAutoReceive();

    final completer = Completer<SendPort>();
    final hostingCompleter = Completer<void>();

    final uiReceivePort = ReceivePort();
    _uiReceivePort = uiReceivePort;
    final RootIsolateToken? rootToken = RootIsolateToken.instance;

    if (rootToken == null) {
      throw Exception('Fatal: RootIsolateToken is null!');
    }

    _streamSubscription = uiReceivePort.listen(
      (message) async {
        if (message is SendPort) {
          if (!completer.isCompleted) {
            completer.complete(message);
          }
          return;
        }
        final typedMessage = message as IsolateMessage;
        // 关闭回执要在代次检查之前处理：shutdown 期间代次已经递增。
        if (typedMessage['command'] == 'shutdown_done') {
          final token = typedMessage['token'];
          if (token is int) {
            _shutdownWaiters.remove(token)?.complete();
          }
          return;
        }
        if (generation != _connectionGeneration) {
          return;
        }

        final status = typedMessage['status'] ?? typedMessage['command'];
        if (status == 'hosting' && !hostingCompleter.isCompleted) {
          _hostIsListening = true;
          hostingCompleter.complete();
        } else if (mode == 'host' &&
            status == 'error' &&
            !hostingCompleter.isCompleted) {
          hostingCompleter.completeError(
            Exception(typedMessage['message'] ?? 'Failed to start server'),
          );
        }
        if (status == 'client_connected' || status == 'connected_to_host') {
          _disconnectRequested = false;
          _setConnectionEstablished(true);
        } else if (status == 'disconnect' ||
            (status == 'error' && typedMessage['fatal'] == 'true')) {
          // 只有致命错误代表连接结束；普通操作错误不影响会话状态。
          _setConnectionEstablished(false);
          if (status == 'disconnect') {
            _completeDisconnectWaiter();
          }
        }
        if (status == 'outgoing_offer_cancelled') {
          final completer = _outgoingOfferCancelCompleter;
          if (completer != null && !completer.isCompleted) {
            completer.complete();
          }
          _outgoingOfferCancelCompleter = null;
        }
        if (status == 'error' && _disconnectRequested) {
          return;
        }
        _publishMessage(typedMessage);
        if (status == 'disconnect') {
          Future.microtask(() => _stopConnectionIfCurrent(generation));
        }
      },
    );

    final receiverIsolate = await Isolate.spawn(
      fileReceiverIsolate,
      [
        uiReceivePort.sendPort,
        rootToken,
      ],
    );
    if (generation != _connectionGeneration) {
      receiverIsolate.kill(priority: Isolate.immediate);
      throw const SocketStartupCancelled();
    }
    _receiverIsolate = receiverIsolate;

    _toIsolateSendPort = await completer.future;
    if (generation != _connectionGeneration) {
      throw const SocketStartupCancelled();
    }

    _toIsolateSendPort!.send({
      'command': 'connect',
      'mode': mode,
      'host': host,
      'port': port,
      'downloadDirectory': downloadDirectory,
      'deviceName': deviceName,
      'autoReceive': autoReceive,
      'deviceType': Platform.isAndroid || Platform.isIOS ? 'phone' : 'laptop',
      'listeningPort': port,
    });

    if (mode == 'host') {
      await hostingCompleter.future.timeout(const Duration(seconds: 10));
    }
  }

  /// 发送单个文件。[clipboard] 为 true 时接收端不落盘，而是把内容写进粘贴板。
  /// [displayName] 覆盖传输中显示的文件名，粘贴板文本用它显示可读名称。
  void sendFile(
    String filePath, {
    String? displayName,
    bool clipboard = false,
  }) {
    if (_toIsolateSendPort == null) {
      return;
    }

    _toIsolateSendPort!.send({
      'command': 'send_file',
      'filePath': filePath,
      'displayName': ?displayName,
      'clipboard': clipboard,
    });
  }

  /// 通知已连接的对端本机改名，避免对方等到重连才看到新名称。
  void updateDeviceName(String deviceName) {
    _toIsolateSendPort?.send({
      'command': 'update_peer_info',
      'deviceName': deviceName,
    });
  }

  /// 更新自动接收开关，后续连接/当前对端都能拿到最新值。
  void updateAutoReceive(bool value) {
    _toIsolateSendPort?.send({
      'command': 'update_auto_receive',
      'autoReceive': value,
    });
  }

  void sendFiles(List<String> filePaths) {
    if (_toIsolateSendPort == null || filePaths.isEmpty) {
      return;
    }

    _toIsolateSendPort!.send({
      'command': 'send_files',
      'filePaths': filePaths,
    });
  }

  /// 逐个发送多个文件：每个文件都是独立的单文件请求，不会合并成批量请求。
  void sendFilesSeparately(List<String> filePaths) {
    final sendPort = _toIsolateSendPort;
    if (sendPort == null || filePaths.isEmpty) {
      return;
    }
    sendPort.send({
      'command': 'send_files_separately',
      'filePaths': filePaths,
    });
  }

  /// 丢弃还没开始发送的排队文件；正在传的文件用 [cancelTransfer] 结束。
  void cancelQueuedSends() {
    _toIsolateSendPort?.send({'command': 'cancel_queued_sends'});
  }

  void pauseTransfer(String fileId, {required bool isReceiver}) {
    _sendTransferControl(
      'pause_transfer',
      fileId,
      role: isReceiver ? 'receiver' : 'sender',
    );
  }

  void resumeTransfer(String fileId, {required bool isReceiver}) {
    _sendTransferControl(
      'resume_transfer',
      fileId,
      role: isReceiver ? 'receiver' : 'sender',
    );
  }

  void cancelTransfer(String fileId) {
    _sendTransferControl('cancel_transfer', fileId);
  }

  void acceptTransfer(String fileId) {
    _sendTransferControl('accept_transfer', fileId);
  }

  /// Accepts every file in a batch request in one command.
  void acceptTransfers(Iterable<String> fileIds) {
    final ids = fileIds.toList(growable: false);
    final sendPort = _toIsolateSendPort;
    if (sendPort == null || ids.isEmpty) return;
    sendPort.send({'command': 'accept_transfers', 'fileIds': ids});
  }

  void declineTransfer(String fileId) {
    _sendTransferControl('decline_transfer', fileId);
  }

  void setDownloadDirectory(String? directory) {
    final sendPort = _toIsolateSendPort;
    if (sendPort == null) return;
    sendPort.send({
      'command': 'set_download_directory',
      'downloadDirectory': directory,
    });
  }

  Future<void> cancelOutgoingOffer() async {
    final sendPort = _toIsolateSendPort;
    if (sendPort == null) return;
    final completer = _outgoingOfferCancelCompleter ??= Completer<void>();
    sendPort.send({'command': 'cancel_outgoing_offer'});
    try {
      await completer.future.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      // The following graceful disconnect still cleans up a closed socket.
    } finally {
      if (identical(_outgoingOfferCancelCompleter, completer)) {
        _outgoingOfferCancelCompleter = null;
      }
    }
  }

  void _sendTransferControl(String command, String fileId, {String? role}) {
    _toIsolateSendPort?.send({
      'command': command,
      'fileId': fileId,
      'role': role,
    });
  }

  /// Replays the request start and latest state for the page that just opened.
  ///
  /// 重放消息带 `replayed` 标记：已经处理过原始消息的监听者（通知服务、主页）
  /// 不能再次按“新请求”处理，否则已接受的请求会重新弹出待批准通知。
  void replayTransferState() {
    for (final entry in _transferStartMessages.entries) {
      _messageStreamController.add({
        ...Map<String, dynamic>.from(entry.value),
        'replayed': true,
      });
      final latestMessage = _transferLatestMessages[entry.key];
      if (latestMessage != null) {
        _messageStreamController.add({
          ...Map<String, dynamic>.from(latestMessage),
          'replayed': true,
        });
      }
    }
  }

  Future<void> disconnect() {
    final sendPort = _toIsolateSendPort;
    if (_uiReceivePort == null || sendPort == null) {
      stopConnection();
      return Future.value();
    }
    _disconnectRequested = true;
    _setConnectionEstablished(false);
    final completer = _disconnectCompleter ??= Completer<void>();
    try {
      sendPort.send({
        'command': 'disconnect',
      });
    } catch (_) {
      stopConnection();
      return Future.value();
    }
    // 隔离进程可能已经不再回执（例如 socket 已死）；超时后强制拆除，调用方不会挂起。
    return completer.future.timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        stopConnection();
      },
    );
  }

  Future<void> stopConnectionGracefully({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    await _runLifecycleOperation(
      () => _stopConnectionGracefully(timeout: timeout),
    );
  }

  Future<void> _stopConnectionGracefully({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    if (_receiverIsolate == null && _toIsolateSendPort == null) {
      stopConnection();
      return;
    }

    try {
      await disconnect().timeout(timeout);
      stopConnection();
    } on TimeoutException {
      stopConnection();
    }
  }

  void stopConnection() {
    final isolate = _receiverIsolate;
    final sendPort = _toIsolateSendPort;
    final subscription = _streamSubscription;
    final port = _uiReceivePort;

    _connectionGeneration++;
    _setConnectionEstablished(false);
    _completeDisconnectWaiter();
    _receiverIsolate = null;
    _toIsolateSendPort = null;
    _streamSubscription = null;
    _uiReceivePort = null;
    _hostIsListening = false;
    _isClientMode = false;
    _disconnectRequested = false;

    if (isolate == null) {
      return;
    }

    if (sendPort == null) {
      // 还没拿到隔离区的发送端口：它还没开始任何平台通道调用，直接销毁。
      unawaited(_closeIsolateTransport(subscription, port));
      isolate.kill(priority: Isolate.immediate);
      return;
    }

    // 隔离区可能还在等平台通道回复（SAF 写入、剪贴板、路径查询等）。后台隔离区
    // 在回复到达前退出会让引擎命中 did_send 断言崩溃，所以先发 shutdown，等它
    // 收完落盘清理并回执后再销毁。
    final token = ++_shutdownToken;
    final completer = Completer<void>();
    _shutdownWaiters[token] = completer;
    sendPort.send({'command': 'shutdown', 'token': token});
    unawaited(
      _disposeIsolateAfterShutdown(
        isolate: isolate,
        subscription: subscription,
        port: port,
        token: token,
        completer: completer,
      ),
    );
  }

  Future<void> _disposeIsolateAfterShutdown({
    required Isolate isolate,
    required StreamSubscription? subscription,
    required ReceivePort? port,
    required int token,
    required Completer<void> completer,
  }) async {
    try {
      await completer.future.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // 平台调用卡住时仍然销毁，避免隔离区泄漏。
    }
    _shutdownWaiters.remove(token);
    await _closeIsolateTransport(subscription, port);
    isolate.kill(priority: Isolate.immediate);
  }

  Future<void> _closeIsolateTransport(
    StreamSubscription? subscription,
    ReceivePort? port,
  ) async {
    await subscription?.cancel();
    port?.close();
  }

  void _completeDisconnectWaiter() {
    final completer = _disconnectCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
    _disconnectCompleter = null;
    final offerCompleter = _outgoingOfferCancelCompleter;
    if (offerCompleter != null && !offerCompleter.isCompleted) {
      offerCompleter.complete();
    }
    _outgoingOfferCancelCompleter = null;
  }

  void _stopConnectionIfCurrent(int generation) {
    if (generation == _connectionGeneration) {
      stopConnection();
    }
  }

  void _setConnectionEstablished(bool value) {
    if (_hasEstablishedConnection == value) {
      return;
    }

    _hasEstablishedConnection = value;
    _connectionStatusController.add(value);
  }

  Map<String, bool> getActiveTransferIsReceived() {
    final result = <String, bool>{};
    for (final entry in _transferStartMessages.entries) {
      final status = entry.value['status'] as String?;
      if (status == 'start') {
        result[entry.key] = true;
      } else if (status == 'send_start') {
        result[entry.key] = false;
      }
    }
    return result;
  }

  /// 判断传入的文件请求是否已经被接受。
  ///
  /// 接受请求不一定经过批准页：用户可以在通知栏直接点“接受”。应用在后台
  /// 时不渲染新帧，批准页要等回到前台才构建，期间收到的接受消息它收不到，
  /// 所以批准页打开前必须按这里记录的请求状态判断是否还需要提示批准。
  bool isIncomingOfferAccepted(String fileId) {
    final startMessage = _transferStartMessages[fileId];
    if (startMessage == null) return false;

    // 接收侧开始写文件前会再发一条不带 pendingAcceptance 的 start 消息。
    if (startMessage['status'] == 'start' &&
        startMessage['pendingAcceptance'] != true) {
      return true;
    }

    final latestStatus = _transferLatestMessages[fileId]?['status'];
    return latestStatus == 'transfer_accepted' ||
        latestStatus == 'progress' ||
        latestStatus == 'completed';
  }

  /// 判断传入的文件请求是否已经被拒绝或取消。
  ///
  /// 与“已接受”同理：用户可能在通知栏直接拒绝请求，或发送方在另一端取消，
  /// 而批准页要等应用回到前台才构建，期间的消息它收不到。批准页打开前先按
  /// 这里记录的最新状态判断请求是否已经结束，已结束就不再显示批准界面。
  bool isIncomingOfferResolved(String fileId) {
    final startMessage = _transferStartMessages[fileId];
    if (startMessage == null) return false;

    final latestStatus = _transferLatestMessages[fileId]?['status'];
    return latestStatus == 'transfer_cancelled' ||
        latestStatus == 'transfer_declined';
  }

  /// 发送方取消请求时，把仍处于待批准状态的传入请求标记为已取消。
  ///
  /// 取消帧本身不带文件 id；批准页可能还没构建、收不到后续消息，所以这里
  /// 把记录里的待批准请求补上结束状态，让批准页打开时能直接关闭。
  void _markPendingIncomingOffersCancelled() {
    for (final entry in _transferStartMessages.entries) {
      final startMessage = entry.value;
      final isPendingIncoming =
          startMessage['status'] == 'start' &&
          startMessage['pendingAcceptance'] == true;
      if (!isPendingIncoming) continue;
      if (_transferLatestMessages.containsKey(entry.key)) continue;
      _transferLatestMessages[entry.key] = {
        'status': 'transfer_cancelled',
        'fileId': entry.key,
      };
    }
  }

  /// 记录一次文件请求的开始状态，供批准页在构建时查询请求是否已被处理。
  ///
  /// 批量请求的 start 没有顶层 fileId，文件 id 在 files 列表里；按列表里的每个
  /// id 分别记录，批量请求才能和单个文件一样按 id 查到请求状态。
  void _recordOfferStart(IsolateMessage message, {required String? fileId}) {
    final startMessage = Map<String, dynamic>.from(message);
    final fileIds = <String>{};

    if (fileId != null) {
      fileIds.add(fileId);
    } else {
      final files = message['files'];
      if (files is List) {
        for (final file in files) {
          if (file is Map && file['fileId'] is String) {
            fileIds.add(file['fileId'] as String);
          }
        }
      }
    }

    for (final id in fileIds) {
      _transferStartMessages[id] = startMessage;
      _transferLatestMessages.remove(id);
    }
  }

  void _publishMessage(IsolateMessage message) {
    final status = message['status'] ?? message['command'];
    if (status == 'offer_cancelled_by_sender') {
      _markPendingIncomingOffersCancelled();
    }
    if (status == 'peer_info') {
      _connectedPeerInfo = Map<String, dynamic>.from(message);
    }
    final fileId = message['fileId'] as String?;
    if (status == 'start' || status == 'send_start') {
      _recordOfferStart(message, fileId: fileId);
    } else if (fileId != null &&
        (status == 'progress' ||
            status == 'send_progress' ||
            status == 'completed' ||
            status == 'send_complete' ||
            status == 'transfer_paused' ||
            status == 'transfer_resumed' ||
            status == 'transfer_pending' ||
            status == 'transfer_accepted' ||
            status == 'transfer_declined' ||
            status == 'transfer_cancelled')) {
      _transferLatestMessages[fileId] = Map<String, dynamic>.from(message);
    }

    _messageStreamController.add(message);
  }
}
