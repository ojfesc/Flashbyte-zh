import 'dart:async';
import 'dart:io';

import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:flashbyte/app/app_settings.dart';
import 'package:flashbyte/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 启动权限门禁。
///
/// 应用依赖通知权限、电池优化豁免（iOS 为后台 App 刷新），Android 还需要
/// 先选择一个 SAF 接收文件夹。未满足时用不可穿透的遮罩挡住界面，并按
/// “通知 → 电池优化 → 接收文件夹”的顺序只显示第一个缺失项的引导框。
class BackgroundPermissionGate extends StatefulWidget {
  const BackgroundPermissionGate({
    required this.child,
    this.onOpenSettings,
    super.key,
  });

  final Widget child;

  /// 从引导框跳到设置页；返回后重新检查接收文件夹。
  final Future<void> Function()? onOpenSettings;

  @override
  State<BackgroundPermissionGate> createState() =>
      _BackgroundPermissionGateState();
}

class _BackgroundPermissionGateState extends State<BackgroundPermissionGate>
    with WidgetsBindingObserver {
  static const MethodChannel _channel = MethodChannel(
    'flashbyte/battery_optimization',
  );

  // true 已放行；false 未放行；null 尚未检查完成
  bool? _batteryExempt;
  bool? _notificationsAllowed;

  /// Android 的 SAF 接收目录；空字符串表示尚未选择。
  String? _downloadDirectory;

  /// 跳到设置页期间临时撤掉遮罩，否则设置页会被门禁挡在下面。
  bool _openingSettings = false;

  // 只有移动端需要申请，桌面端没有对应开关
  bool get _isMobile => Platform.isAndroid || Platform.isIOS;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // 从系统设置返回时重新检查：放行后对应的引导框自动消失
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 生命周期写进日志，用于核对传输中断是否发生在应用切到后台之后。
    debugPrint('[SESSION] app lifecycle ${state.name}');
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    if (!_isMobile) {
      if (mounted && _batteryExempt != true) {
        setState(() {
          _batteryExempt = true;
          _notificationsAllowed = true;
        });
      }
      return;
    }

    final batteryExempt = await _readBatteryExempt();
    final notificationsAllowed = await _readNotificationsAllowed();
    final downloadDirectory = Platform.isAndroid
        ? await AppSettings.getDownloadDirectory()
        : '';
    if (!mounted) return;
    if (batteryExempt != _batteryExempt ||
        notificationsAllowed != _notificationsAllowed ||
        downloadDirectory != _downloadDirectory) {
      setState(() {
        _batteryExempt = batteryExempt;
        _notificationsAllowed = notificationsAllowed;
        _downloadDirectory = downloadDirectory;
      });
    }
  }

  Future<bool> _readBatteryExempt() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          true;
    } on MissingPluginException {
      // 原生侧没有实现该通道时不拦截，避免旧安装包被永久挡住
      return true;
    } on PlatformException {
      return true;
    }
  }

  Future<bool> _readNotificationsAllowed() async {
    try {
      return await AwesomeNotifications().isNotificationAllowed();
    } catch (_) {
      // 查询失败时不拦截，避免把用户挡在门外
      return true;
    }
  }

  Future<void> _openNotificationSettings() async {
    try {
      await AwesomeNotifications().showNotificationConfigPage();
    } catch (_) {
      // 系统页面打开失败时忽略，回到应用后会重新检查
    }
  }

  Future<void> _openBatterySettings() async {
    try {
      await _channel.invokeMethod<void>('openAppInfoSettings');
    } on MissingPluginException {
      // 原生侧未实现，忽略
    } on PlatformException {
      // 系统页面打开失败，忽略
    }
  }

  bool get _needsNotificationPermission => _notificationsAllowed == false;

  bool get _needsBatteryExemption => _batteryExempt == false;

  bool get _needsDownloadFolder =>
      Platform.isAndroid &&
      _downloadDirectory != null &&
      _downloadDirectory!.isEmpty;

  Future<void> _openSettings() async {
    final callback = widget.onOpenSettings;
    if (callback == null) {
      return;
    }
    setState(() => _openingSettings = true);
    try {
      await callback();
    } finally {
      if (mounted) {
        setState(() => _openingSettings = false);
        unawaited(_refresh());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // 设置页在 Navigator 里，遮罩必须临时撤掉，否则用户点不到。
    if (_openingSettings) {
      return widget.child;
    }
    if (!_isMobile ||
        (!_needsNotificationPermission &&
            !_needsBatteryExemption &&
            !_needsDownloadFolder)) {
      return widget.child;
    }

    // 遮罩铺满整个应用，点击不会穿透；同一时刻只显示一个引导框
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        const ModalBarrier(color: Color(0x99000000), dismissible: false),
        Center(
          child: _needsNotificationPermission
              ? _NotificationPermissionDialog(onGo: _openNotificationSettings)
              : _needsBatteryExemption
                  ? _BatteryPermissionDialog(onGo: _openBatterySettings)
                  : _DownloadFolderDialog(onGo: _openSettings),
        ),
      ],
    );
  }
}

/// 通知权限引导框：说明用途后跳系统通知设置，不提供跳过。
class _NotificationPermissionDialog extends StatelessWidget {
  const _NotificationPermissionDialog({required this.onGo});

  final VoidCallback onGo;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.notificationPermissionTitle),
      content: Text(l10n.notificationPermissionMessage),
      actions: [
        FilledButton(onPressed: onGo, child: Text(l10n.goToEnable)),
      ],
    );
  }
}

/// 电池优化/后台刷新引导框：属于应用后台运行的前提，不提供跳过。
class _BatteryPermissionDialog extends StatelessWidget {
  const _BatteryPermissionDialog({required this.onGo});

  final VoidCallback onGo;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final isIos = Platform.isIOS;
    return AlertDialog(
      title: Text(
        isIos
            ? l10n.backgroundRefreshGateTitle
            : l10n.batteryOptimizationGateTitle,
      ),
      content: Text(
        isIos
            ? l10n.backgroundRefreshGateMessage
            : l10n.batteryOptimizationGateMessage,
      ),
      actions: [
        FilledButton(onPressed: onGo, child: Text(l10n.goToEnable)),
      ],
    );
  }
}

/// 接收文件夹引导框：Android 首次启动必须先去设置页选 SAF 目录。
class _DownloadFolderDialog extends StatelessWidget {
  const _DownloadFolderDialog({required this.onGo});

  final VoidCallback onGo;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.downloadFolderGateTitle),
      content: Text(l10n.downloadFolderGateMessage),
      actions: [
        FilledButton(onPressed: onGo, child: Text(l10n.goToSettings)),
      ],
    );
  }
}
