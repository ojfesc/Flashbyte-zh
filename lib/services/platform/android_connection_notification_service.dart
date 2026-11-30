import 'dart:async';
import 'dart:io';

import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:fast_file_picker/fast_file_picker.dart';
import 'package:flashbyte/app/app_settings.dart';
import 'package:flashbyte/app/controllers/app_locale_controller.dart';
import 'package:flashbyte/services/platform/transfer_foreground_service.dart';
import 'package:flashbyte/services/transfer/socket_service.dart';
import 'package:flutter/widgets.dart';

class AndroidConnectionNotificationService with WidgetsBindingObserver {
  AndroidConnectionNotificationService._();

  static final AndroidConnectionNotificationService instance =
      AndroidConnectionNotificationService._();

  static const int _foregroundServiceId = 8050;
  static const int _progressNotificationId = 8051;
  static const int _offerNotificationId = 8052;
  static const int _actionErrorNotificationId = 8053;

  static const String _connectionChannelKey = 'tcp_connection_service';
  static const String _progressChannelKey = 'file_transfer_progress';
  static const String _offerChannelKey = 'file_offers';
  static const Duration _progressUpdateInterval = Duration(milliseconds: 500);

  static const String _actionPause = 'progress_pause';
  static const String _actionCancel = 'progress_cancel';
  static const String _actionSendFile = 'notif_send_file';
  static const String _actionDisconnect = 'notif_disconnect';
  static const String _actionAcceptFile = 'offer_accept';
  static const String _actionDeclineFile = 'offer_decline';
  static const String _actionCancelOffer = 'offer_cancel';

  final Map<String, _TransferProgress> _activeTransfers = {};
  final Set<String> _pausedTransfers = {};
  final Set<String> _pendingOffers = {};

  /// 当前请求是否为批量请求；决定通知按键用“全部”还是单个措辞与范围。
  bool _requestIsBatch = false;

  /// 批量请求包含的文件 id；“全部暂停/全部取消”按这份表下发控制帧。
  List<String> _requestBatchIds = [];

  /// 本请求里已经结束的文件 id，批量操作时跳过。
  final Set<String> _finishedTransfers = {};

  // 待批准批量请求的文件 id，按发送顺序保存；首个 id 是接受/拒绝的目标。
  final List<String> _pendingBatchIds = [];

  // 已接受、仍在传输的批量请求文件 id；取消时整批处理。
  final List<String> _activeBatchIds = [];

  // 进度通知聚焦的文件 id：批量传输时跟随正在传输的文件，而不是最后一个。
  String? _progressFocusFileId;

  StreamSubscription<bool>? _connectionSubscription;
  StreamSubscription<Map<String, dynamic>>? _messageSubscription;
  Timer? _progressNotificationTimer;
  DateTime? _lastProgressNotificationUpdate;
  bool _initialized = false;

  /// Set when Android rejects a foreground-service start because the app is in
  /// the background. The start is retried when the app becomes visible again.
  bool _foregroundServiceStartPending = false;
  bool _foregroundServiceStartInFlight = false;

  /// Keeps the foreground service alive between accepting an offer and the
  /// first transfer message, so the accept path cannot stop it in between.
  bool _foregroundServiceKeepAlive = false;

  /// 缓存的应用语言代码，用于通知文本本地化。
  String _languageCode = 'system';

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    if (!Platform.isAndroid) return;

    WidgetsBinding.instance.addObserver(this);
    _languageCode = await AppSettings.getLanguage();
    AppLocaleController.instance.addListener(_syncLanguage);

    _connectionSubscription = SocketService.instance.connectionStatusStream
        .listen(_handleConnectionChanged);
    _messageSubscription = SocketService.instance.messageStream.listen(
      _handleSocketMessage,
    );

    if (SocketService.instance.hasEstablishedConnection) {
      unawaited(_handleConnectionChanged(true));
    }
  }

  /// 将应用语言设置同步到通知文本缓存。
  void _syncLanguage() {
    final code = AppLocaleController.instance.languageCode;
    if (code != _languageCode) {
      _languageCode = code;
    }
  }

  /// 根据应用语言或系统语言返回中英文文本。
  String _t(String en, String zh) {
    final code = _languageCode;
    if (code == 'zh') return zh;
    if (code == 'en') return en;
    return Platform.localeName.toLowerCase().startsWith('zh') ? zh : en;
  }

  /// Whether a queued or running transfer needs the foreground service.
  bool get _foregroundServiceNeeded =>
      _activeTransfers.isNotEmpty ||
      _activeBatchIds.isNotEmpty ||
      _pendingOffers.isNotEmpty ||
      _foregroundServiceKeepAlive;

  /// Starts the foreground service while a transfer is queued or running and
  /// stops it once nothing is left to keep alive.
  void _syncForegroundService() {
    if (!Platform.isAndroid) return;
    if (_foregroundServiceNeeded) {
      unawaited(_ensureForegroundService());
      return;
    }
    _foregroundServiceStartPending = false;
    unawaited(TransferForegroundService.stop());
  }

  /// Attempts a foreground-service start and remembers a rejected background
  /// start so it can be retried from [didChangeAppLifecycleState].
  Future<void> _ensureForegroundService() async {
    if (!Platform.isAndroid ||
        _foregroundServiceStartInFlight ||
        !_foregroundServiceNeeded) {
      return;
    }
    _foregroundServiceStartInFlight = true;
    try {
      final started = await TransferForegroundService.start();
      if (!started) {
        if (_foregroundServiceNeeded) {
          _foregroundServiceStartPending = true;
          debugPrint('[FGS] start rejected; retrying when app resumes');
        }
        return;
      }
      _foregroundServiceStartPending = false;
      if (!_foregroundServiceNeeded) {
        await TransferForegroundService.stop();
      }
    } finally {
      _foregroundServiceStartInFlight = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _foregroundServiceStartPending &&
        _foregroundServiceNeeded) {
      unawaited(_ensureForegroundService());
    }
  }

  Future<void> handleNotificationAction(ReceivedAction receivedAction) async {
    final action = receivedAction.buttonKeyPressed;
    switch (action) {
      case _actionPause:
        // 批量请求按整批处理，单文件请求只处理当前传输。
        if (_requestIsBatch) {
          _toggleAllPaused();
        } else {
          _toggleSinglePaused();
        }
        break;
      case _actionCancel:
        if (_requestIsBatch) {
          _cancelAllTransfers();
        } else {
          _cancelSingleTransfer();
        }
        break;
      case _actionSendFile:
        await _pickAndSendFile();
        break;
      case _actionDisconnect:
        unawaited(SocketService.instance.disconnect());
        break;
      case _actionAcceptFile:
        _acceptPendingOffer();
        break;
      case _actionDeclineFile:
        _declinePendingOffer();
        break;
      case _actionCancelOffer:
        _cancelPendingOffer();
        break;
    }
  }

  Future<void> handleNotificationDismissed(
    ReceivedAction receivedAction,
  ) async {
    if (receivedAction.id == _foregroundServiceId &&
        SocketService.instance.hasEstablishedConnection) {
      unawaited(_showConnectionNotification());
    }
  }

  String? _activeTransferFileId() {
    final focus = _progressFocusFileId;
    if (focus != null && _activeTransfers.containsKey(focus)) {
      return focus;
    }
    if (_activeTransfers.isNotEmpty) return _activeTransfers.keys.last;
    final activeTransfers = SocketService.instance
        .getActiveTransferIsReceived();
    return activeTransfers.keys.isEmpty ? null : activeTransfers.keys.last;
  }

  /// 返回传输方向；无法确定时返回 null，宁可不动也不发错方向的控制帧。
  bool? _activeTransferIsReceived(String fileId) {
    final transfer = _activeTransfers[fileId];
    if (transfer != null) return transfer.isReceived;
    return SocketService.instance.getActiveTransferIsReceived()[fileId];
  }

  /// 正在传输的文件 id；通知服务还没记录时退回 SocketService 的记录。
  List<String> _activeTransferIds() {
    if (_activeTransfers.isNotEmpty) return _activeTransfers.keys.toList();
    return SocketService.instance.getActiveTransferIsReceived().keys.toList();
  }

  /// 通知栏的暂停键按整批处理：未全部暂停时全部暂停，全部暂停后变为全部继续。
  void _toggleAllPaused() {
    final fileIds = _batchTransferIds();
    if (fileIds.isEmpty) return;
    final resume = fileIds.every(_pausedTransfers.contains);
    for (final fileId in fileIds) {
      final isReceiver = _activeTransferIsReceived(fileId);
      if (isReceiver == null) continue;
      if (resume) {
        SocketService.instance.resumeTransfer(fileId, isReceiver: isReceiver);
      } else {
        SocketService.instance.pauseTransfer(fileId, isReceiver: isReceiver);
      }
    }
  }

  /// 批量操作的目标：本请求里还没结束的文件；没有记录时退回当前正在传的文件。
  List<String> _batchTransferIds() {
    final ids = [
      for (final fileId in _requestBatchIds)
        if (!_finishedTransfers.contains(fileId)) fileId,
    ];
    if (ids.isNotEmpty) return ids;
    return _activeTransferIds();
  }

  /// 新请求开始：清空上一请求的批量文件和已完成标记。
  void _startNewRequest() {
    _requestBatchIds = [];
    _finishedTransfers.clear();
  }

  /// 单文件请求的暂停键：只切换当前正在传的那个文件。
  void _toggleSinglePaused() {
    final fileId = _activeTransferFileId();
    if (fileId == null) return;
    final isReceiver = _activeTransferIsReceived(fileId);
    if (isReceiver == null) return;
    if (_pausedTransfers.contains(fileId)) {
      SocketService.instance.resumeTransfer(fileId, isReceiver: isReceiver);
    } else {
      SocketService.instance.pauseTransfer(fileId, isReceiver: isReceiver);
    }
  }

  /// 单文件请求的取消键：只取消当前正在传的那个文件。
  void _cancelSingleTransfer() {
    final fileId = _activeTransferFileId();
    if (fileId == null) return;
    SocketService.instance.cancelTransfer(fileId);
  }

  /// 通知栏的取消键按整批处理：取消本请求里所有还没结束的文件。
  void _cancelAllTransfers() {
    final fileIds = _batchTransferIds();
    _activeBatchIds.clear();
    if (fileIds.isEmpty) {
      _cancelActiveTransfer();
      _startNewRequest();
      return;
    }
    for (final fileId in fileIds) {
      SocketService.instance.cancelTransfer(fileId);
      // 立刻从正在传输的集合里移除，避免进度通知一直留在通知中心。
      _completeTransfer({'fileId': fileId});
    }
    _startNewRequest();
  }

  void _cancelActiveTransfer() {
    if (_activeBatchIds.isNotEmpty) {
      final batchIds = List<String>.of(_activeBatchIds);
      _activeBatchIds.clear();
      for (final fileId in batchIds) {
        SocketService.instance.cancelTransfer(fileId);
      }
      return;
    }

    final fileId = _activeTransferFileId();
    if (fileId == null) return;
    SocketService.instance.cancelTransfer(fileId);
  }

  Future<void> _pickAndSendFile() async {
    if (!SocketService.instance.hasEstablishedConnection) {
      _showActionError(_t('No device is connected.', '当前没有连接设备。'));
      return;
    }

    try {
      final pickedFile = await FastFilePicker.pickFile();
      if (pickedFile == null) return;
      final fileLocation = Platform.isAndroid && pickedFile.uri != null
          ? pickedFile.uri
          : pickedFile.path;
      if (fileLocation == null) {
        _showActionError(
          _t('Could not read the selected file.', '无法读取所选文件。'),
        );
        return;
      }
      SocketService.instance.sendFile(fileLocation);
    } catch (error, stackTrace) {
      _showActionError(
        _t('Could not open the file picker.', '无法打开文件选择器。'),
      );
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'flashbyte notifications',
          context: ErrorDescription('pick and send file'),
        ),
      );
    }
  }

  /// 通知栏操作失败时给出一条可见提示，避免点击后没有任何反馈。
  void _showActionError(String message) {
    unawaited(
      AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _actionErrorNotificationId,
          channelKey: _offerChannelKey,
          title: _t('Cannot send file', '无法发送文件'),
          body: message,
          category: NotificationCategory.Error,
          autoDismissible: true,
          showWhen: true,
          displayOnForeground: true,
          displayOnBackground: true,
        ),
      ),
    );
  }

  String get _peerName {
    final info = SocketService.instance.connectedPeerInfo;
    if (info == null) return _t('Unknown', '未知设备');
    final name = info['name'];
    return name is String ? name : _t('Unknown', '未知设备');
  }

  Future<void> _handleConnectionChanged(bool isConnected) async {
    if (isConnected) {
      // Shown when a transfer starts (after acceptance)
      return;
    }

    _activeTransfers.clear();
    _pausedTransfers.clear();
    _pendingOffers.clear();
    _pendingBatchIds.clear();
    _activeBatchIds.clear();
    _progressFocusFileId = null;
    _foregroundServiceKeepAlive = false;
    _progressNotificationTimer?.cancel();
    _progressNotificationTimer = null;
    _syncForegroundService();
    unawaited(AwesomeNotifications().cancel(_progressNotificationId));
    unawaited(AwesomeNotifications().cancel(_offerNotificationId));
    unawaited(AwesomeNotifications().cancel(_foregroundServiceId));
  }

  Future<void> _showConnectionNotification() async {
    if (!Platform.isAndroid) return;

    final hasTransfers = _activeTransfers.isNotEmpty;
    final actions = hasTransfers
        ? <NotificationActionButton>[]
        : [
            NotificationActionButton(
              key: _actionSendFile,
              label: _t('Send file', '发送文件'),
              actionType: ActionType.Default,
              autoDismissible: false,
            ),
            NotificationActionButton(
              key: _actionDisconnect,
              label: _t('Disconnect', '断开连接'),
              actionType: ActionType.SilentAction,
              autoDismissible: false,
            ),
          ];

    try {
      await AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _foregroundServiceId,
          channelKey: _connectionChannelKey,
          title: 'Flashbyte',
          body: _t('Connected to $_peerName', '已连接到 $_peerName'),
          category: NotificationCategory.Service,
          autoDismissible: false,
          showWhen: false,
          displayOnForeground: true,
          displayOnBackground: true,
          wakeUpScreen: false,
        ),
        actionButtons: actions.isEmpty ? null : actions,
      );
    } catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'flashbyte notifications',
          context: ErrorDescription('show connection notification'),
        ),
      );
    }
  }

  void _handleSocketMessage(Map<String, dynamic> message) {
    // 重放消息只用于分享页重建列表；通知服务已经处理过对应的原始消息，
    // 再按“新请求”处理会把已接受的批量请求重新弹成待批准通知。
    if (message['replayed'] == true) {
      return;
    }

    final status = message['status'] ?? message['command'];

    switch (status) {
      case 'peer_info':
        // Shown when a transfer starts (after acceptance)
        break;
      case 'send_start':
        if (message['pendingAcceptance'] == true) {
          // 请求开始时记下是单文件还是批量，通知按键据此选择“全部”还是单个。
          // 等待批准的文件不算“正在传输”，否则取消后会留下一条进度通知。
          _requestIsBatch = message['isBatch'] == true;
          _startNewRequest();
          _showSenderPendingNotification(message);
          if (_requestIsBatch) {
            _requestBatchIds = List<String>.of(_pendingBatchIds);
          }
        } else {
          _startTransfer(message, isReceived: false);
        }
        break;
      case 'start':
        if (message['pendingAcceptance'] == true) {
          _requestIsBatch = message['isBatch'] == true;
          _startNewRequest();
          if (_requestIsBatch) {
            _showReceiverBatchNotification(message);
            _requestBatchIds = List<String>.of(_pendingBatchIds);
          } else {
            _showReceiverOfferNotification(message);
          }
        } else {
          _startTransfer(message, isReceived: true);
        }
        break;
      case 'send_progress':
      case 'progress':
        {
          _updateTransfer(message);
          final fileId = message['fileId'] as String?;
          if (fileId != null && _pendingOffers.contains(fileId)) {
            _handleOfferResolved(message);
            if (_activeTransfers.containsKey(fileId)) {
              unawaited(_showConnectionNotification());
              _scheduleProgressNotificationUpdate(force: true);
            }
          }
          break;
        }
      case 'transfer_paused':
        _markTransferPaused(message);
        break;
      case 'transfer_resumed':
        _markTransferResumed(message);
        break;
      case 'transfer_accepted':
        {
          final fileId = message['fileId'] as String?;
          _resolveOffer(message);
          if (fileId != null && _activeTransfers.containsKey(fileId)) {
            unawaited(_showConnectionNotification());
            _scheduleProgressNotificationUpdate(force: true);
          }
          break;
        }
      case 'transfer_declined':
        _resolveOffer(message);
        _completeTransfer(message);
        break;
      case 'transfer_cancelled':
        _resolveOffer(message);
        _completeTransfer(message);
        break;
      case 'send_complete':
      case 'completed':
      case 'error':
      case 'disconnect':
        _completeTransfer(message);
        if (status == 'disconnect' || status == 'error') {
          unawaited(AwesomeNotifications().cancel(_foregroundServiceId));
        }
        break;
      case 'outgoing_offer_cancelled':
      case 'offer_cancelled_by_sender':
        _handleOfferCancelledBySender();
        break;
    }
  }

  void _startTransfer(
    Map<String, dynamic> message, {
    required bool isReceived,
  }) {
    final fileId = message['fileId'] as String?;
    if (fileId == null) return;

    _activeTransfers[fileId] = _TransferProgress(
      fileId: fileId,
      isReceived: isReceived,
      direction: isReceived ? 'receiving' : 'sending',
      fileName: message['fileName'] as String? ?? 'file',
      progress: 0,
    );

    _foregroundServiceKeepAlive = false;
    if (_pendingOffers.contains(fileId)) {
      _syncForegroundService();
      return;
    }

    // 传输开始后保持前台服务，结束后再释放。
    _syncForegroundService();
    _progressFocusFileId = fileId;
    unawaited(_showConnectionNotification());
    _scheduleProgressNotificationUpdate(force: true);
  }

  void _updateTransfer(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    final progress = (message['progress'] as num?)?.toDouble();
    if (fileId == null || progress == null) return;

    final transfer = _activeTransfers[fileId];
    if (transfer == null) return;

    _progressFocusFileId = fileId;
    final nextPercent = (progress.clamp(0.0, 1.0) * 100).floor();
    if (nextPercent == transfer.lastShownPercent) return;

    transfer
      ..progress = progress.clamp(0.0, 1.0)
      ..lastShownPercent = nextPercent;

    if (nextPercent >= 100) return;

    _scheduleProgressNotificationUpdate();
  }

  void _markTransferPaused(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    if (fileId == null) return;
    _pausedTransfers.add(fileId);
    _scheduleProgressNotificationUpdate();
  }

  void _markTransferResumed(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    if (fileId == null) return;
    _pausedTransfers.remove(fileId);
    _scheduleProgressNotificationUpdate();
  }

  void _completeTransfer(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    if (fileId == null) {
      _activeTransfers.clear();
      _pausedTransfers.clear();
      _progressFocusFileId = null;
      _activeBatchIds.clear();
    } else {
      _activeTransfers.remove(fileId);
      _pausedTransfers.remove(fileId);
      _activeBatchIds.remove(fileId);
      _finishedTransfers.add(fileId);
      if (_progressFocusFileId == fileId) {
        _progressFocusFileId = null;
      }
    }

    if (_activeTransfers.isEmpty) {
      _progressNotificationTimer?.cancel();
      _progressNotificationTimer = null;
      _syncForegroundService();
      unawaited(AwesomeNotifications().cancel(_progressNotificationId));
      unawaited(_showConnectionNotification());
      // 本次请求结束，清掉批量标记，下一请求重新记录。
      _requestIsBatch = false;
      _requestBatchIds = [];
      _finishedTransfers.clear();
    }

    if (_activeTransfers.isNotEmpty) {
      _scheduleProgressNotificationUpdate();
    }
  }

  void _showSenderPendingNotification(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    final fileName = message['fileName'] as String? ?? 'file';
    if (fileId == null) return;

    _pendingOffers.add(fileId);
    if (message['isBatch'] == true && !_pendingBatchIds.contains(fileId)) {
      _pendingBatchIds.add(fileId);
    }
    _syncForegroundService();
    final body = _pendingBatchIds.length > 1
        ? _t(
            '${_pendingBatchIds.length} files',
            '${_pendingBatchIds.length} 个文件',
          )
        : fileName;

    unawaited(
      AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _offerNotificationId,
          channelKey: _offerChannelKey,
          title: _t('Waiting for receiver to accept', '等待接收方接受'),
          body: body,
          locked: true,
          autoDismissible: false,
          showWhen: false,
          displayOnForeground: true,
          displayOnBackground: true,
        ),
        actionButtons: [
          NotificationActionButton(
            key: _actionCancelOffer,
            label: _requestIsBatch ? _t('Cancel all', '全部取消') : _t('Cancel', '取消'),
            actionType: ActionType.SilentAction,
            autoDismissible: false,
          ),
        ],
      ),
    );
  }

  void _showReceiverOfferNotification(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    final fileName = message['fileName'] as String? ?? 'file';
    if (fileId == null) return;

    _pendingOffers.add(fileId);
    _syncForegroundService();

    unawaited(
      AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _offerNotificationId,
          channelKey: _offerChannelKey,
          title: _t('Incoming file', '接收文件'),
          body: fileName,
          locked: true,
          autoDismissible: false,
          showWhen: false,
          displayOnForeground: true,
          displayOnBackground: true,
        ),
        actionButtons: [
          NotificationActionButton(
            key: _actionAcceptFile,
            label: _t('Receive', '接收'),
            actionType: ActionType.SilentAction,
            autoDismissible: false,
          ),
          NotificationActionButton(
            key: _actionDeclineFile,
            label: _t('Decline', '拒绝'),
            actionType: ActionType.SilentAction,
            autoDismissible: false,
          ),
        ],
      ),
    );
  }

  /// 批量接收通知：file_batch 的 start 没有顶层 fileId，按文件列表展示。
  void _showReceiverBatchNotification(Map<String, dynamic> message) {
    final rawFiles = message['files'] as List<dynamic>?;
    if (rawFiles == null || rawFiles.isEmpty) return;

    final fileIds = <String>[];
    for (final file in rawFiles) {
      if (file is Map && file['fileId'] is String) {
        fileIds.add(file['fileId'] as String);
      }
    }
    if (fileIds.isEmpty) return;

    _pendingOffers.addAll(fileIds);
    _pendingBatchIds
      ..clear()
      ..addAll(fileIds);
    _syncForegroundService();

    unawaited(
      AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _offerNotificationId,
          channelKey: _offerChannelKey,
          title: _t('Incoming files', '接收多个文件'),
          body: _t('${fileIds.length} files', '${fileIds.length} 个文件'),
          locked: true,
          autoDismissible: false,
          showWhen: false,
          displayOnForeground: true,
          displayOnBackground: true,
        ),
        actionButtons: [
          NotificationActionButton(
            key: _actionAcceptFile,
            label: _t('Accept all', '全部接收'),
            actionType: ActionType.SilentAction,
            autoDismissible: false,
          ),
          NotificationActionButton(
            key: _actionDeclineFile,
            label: _t('Decline all', '全部拒绝'),
            actionType: ActionType.SilentAction,
            autoDismissible: false,
          ),
        ],
      ),
    );
  }

  void _handleOfferResolved(Map<String, dynamic> message) {
    final status = message['status'];
    final fileId = message['fileId'] as String?;
    if (fileId != null) {
      _pendingOffers.remove(fileId);
    }
    if (status == 'transfer_accepted') {
      _foregroundServiceKeepAlive = true;
    } else if (status == 'transfer_declined' ||
        status == 'transfer_cancelled') {
      _foregroundServiceKeepAlive = false;
    }
    if (_pendingOffers.isEmpty) {
      unawaited(AwesomeNotifications().cancel(_offerNotificationId));
    }
    _syncForegroundService();
  }

  /// 请求被接受/拒绝/取消时同步通知状态；批量请求的首个文件结束时清整组。
  void _resolveOffer(Map<String, dynamic> message) {
    final fileId = message['fileId'] as String?;
    final accepted = message['status'] == 'transfer_accepted';
    if (accepted) {
      _foregroundServiceKeepAlive = true;
    } else if (message['status'] == 'transfer_declined' ||
        message['status'] == 'transfer_cancelled') {
      _foregroundServiceKeepAlive = false;
    }
    if (fileId != null &&
        _pendingBatchIds.isNotEmpty &&
        fileId == _pendingBatchIds.first) {
      if (accepted) {
        _activeBatchIds
          ..clear()
          ..addAll(_pendingBatchIds);
      }
      _clearPendingOfferGroup();
      return;
    }
    _handleOfferResolved(message);
  }

  /// 批量请求只显示一条通知，处理后把整组从待批准集合移除并收起通知。
  void _clearPendingOfferGroup() {
    if (_pendingBatchIds.isNotEmpty) {
      for (final fileId in _pendingBatchIds) {
        _pendingOffers.remove(fileId);
      }
      _pendingBatchIds.clear();
    }
    if (_pendingOffers.isEmpty) {
      unawaited(AwesomeNotifications().cancel(_offerNotificationId));
    }
    _syncForegroundService();
  }

  /// 接受/拒绝的目标：批量请求取首个文件，普通请求取最早的一条。
  String? _nextPendingOfferId() {
    if (_pendingBatchIds.isNotEmpty) return _pendingBatchIds.first;
    if (_pendingOffers.isEmpty) return null;
    return _pendingOffers.first;
  }

  void _handleOfferCancelledBySender() {
    _pendingOffers.clear();
    _pendingBatchIds.clear();
    _foregroundServiceKeepAlive = false;
    unawaited(AwesomeNotifications().cancel(_offerNotificationId));
    _syncForegroundService();
  }

  void _acceptPendingOffer() {
    final fileId = _nextPendingOfferId();
    if (fileId == null) return;
    _foregroundServiceKeepAlive = true;
    final batchIds = _pendingBatchIds.isNotEmpty
        ? List<String>.of(_pendingBatchIds)
        : <String>[fileId];
    SocketService.instance.acceptTransfers(batchIds);
    if (_pendingBatchIds.isNotEmpty) {
      _activeBatchIds
        ..clear()
        ..addAll(_pendingBatchIds);
    }
    _clearPendingOfferGroup();
  }

  void _declinePendingOffer() {
    final fileId = _nextPendingOfferId();
    if (fileId == null) return;
    _foregroundServiceKeepAlive = false;
    // 批量请求逐个拒绝，对端才能把整批待批准状态清掉。
    final targets = _pendingBatchIds.isNotEmpty
        ? List<String>.of(_pendingBatchIds)
        : [fileId];
    for (final target in targets) {
      SocketService.instance.declineTransfer(target);
    }
    _clearPendingOfferGroup();
    _startNewRequest();
  }

  void _cancelPendingOffer() {
    if (_pendingOffers.isEmpty) return;

    _foregroundServiceKeepAlive = false;
    // 取消要落到发送队列：只结束请求协商时，发送方仍会停在等待同意的循环里，
    // 接收方之后接受仍会开始传输。逐个文件取消传输后，隔离区会标记已取消、
    // 通知接收方，并把 transfer_cancelled 推给界面。
    for (final fileId in List<String>.of(_pendingOffers)) {
      SocketService.instance.cancelTransfer(fileId);
    }

    // 同时收起待批准通知并清空本次请求记录，避免通知一直留在通知中心。
    _clearPendingOfferGroup();
    _startNewRequest();

    // 结束本次请求协商，让审批页等界面按“已取消”关闭。
    unawaited(SocketService.instance.cancelOutgoingOffer());
  }

  /// 进度通知要展示/操作的传输：优先跟随正在传输的文件，取不到时退回最后登记的一个。
  _TransferProgress? _progressTransfer() {
    final focus = _progressFocusFileId;
    if (focus != null) {
      final transfer = _activeTransfers[focus];
      if (transfer != null) return transfer;
    }
    return _activeTransfers.isEmpty ? null : _activeTransfers.values.last;
  }

  void _scheduleProgressNotificationUpdate({bool force = false}) {
    final transfer = _progressTransfer();
    if (transfer == null) return;

    final percent = (transfer.progress.clamp(0.0, 1.0) * 100).floor();
    if (percent >= 100) return;

    if (force || _lastProgressNotificationUpdate == null) {
      _progressNotificationTimer?.cancel();
      _progressNotificationTimer = null;
      unawaited(_showProgressNotification());
      return;
    }

    final elapsed = DateTime.now().difference(_lastProgressNotificationUpdate!);
    if (elapsed >= _progressUpdateInterval) {
      _progressNotificationTimer?.cancel();
      _progressNotificationTimer = null;
      unawaited(_showProgressNotification());
      return;
    }

    _progressNotificationTimer ??= Timer(
      _progressUpdateInterval - elapsed,
      () {
        _progressNotificationTimer = null;
        unawaited(_showProgressNotification());
      },
    );
  }

  Future<void> _showProgressNotification() async {
    final transfer = _progressTransfer();
    if (transfer == null) return;

    final percent = (transfer.progress.clamp(0.0, 1.0) * 100).floor();
    if (percent >= 100) return;

    _lastProgressNotificationUpdate = DateTime.now();

    final activeIds = _activeTransferIds();
    final batch = _requestIsBatch;
    final allPaused = batch
        ? activeIds.isNotEmpty && activeIds.every(_pausedTransfers.contains)
        : _pausedTransfers.contains(transfer.fileId);
    final directionLabel = transfer.direction == 'receiving'
        ? _t('Receiving', '接收中')
        : _t('Sending', '发送中');
    final actions = [
      NotificationActionButton(
        key: _actionPause,
        label: batch
            ? (allPaused
                  ? _t('Resume all', '全部继续')
                  : _t('Pause all', '全部暂停'))
            : (allPaused ? _t('Resume', '继续') : _t('Pause', '暂停')),
        actionType: ActionType.SilentAction,
        autoDismissible: false,
      ),
      NotificationActionButton(
        key: _actionCancel,
        label: batch ? _t('Cancel all', '全部取消') : _t('Cancel', '取消'),
        actionType: ActionType.SilentAction,
        autoDismissible: false,
      ),
    ];

    try {
      await AwesomeNotifications().createNotification(
        content: NotificationContent(
          id: _progressNotificationId,
          channelKey: _progressChannelKey,
          title: '$directionLabel ${transfer.fileName}',
          body: _t('$percent% complete', '$percent% 完成'),
          notificationLayout: NotificationLayout.ProgressBar,
          locked: true,
          progress: percent.toDouble(),
          autoDismissible: false,
          showWhen: false,
          displayOnForeground: true,
          displayOnBackground: true,
          category: NotificationCategory.Progress,
        ),
        actionButtons: actions,
      );
    } catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'flashbyte notifications',
          context: ErrorDescription('show progress notification'),
        ),
      );
    }
  }

  Future<void> dispose() async {
    WidgetsBinding.instance.removeObserver(this);
    _progressNotificationTimer?.cancel();
    AppLocaleController.instance.removeListener(_syncLanguage);
    await _connectionSubscription?.cancel();
    await _messageSubscription?.cancel();
    await AwesomeNotifications().cancel(_foregroundServiceId);
  }
}

class _TransferProgress {
  _TransferProgress({
    required this.fileId,
    required this.isReceived,
    required this.direction,
    required this.fileName,
    required this.progress,
  });

  final String fileId;
  final bool isReceived;

  /// 语言无关的方向标识：`receiving` 或 `sending`。
  final String direction;
  final String fileName;
  double progress;
  int lastShownPercent = -1;
}
