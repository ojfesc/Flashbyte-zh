import 'dart:async';

import 'package:fast_file_picker/fast_file_picker.dart';
import 'package:flashbyte/app/controllers/app_appearance_controller.dart';
import 'package:flashbyte/app/controllers/app_locale_controller.dart';
import 'package:flashbyte/services/platform/android_saf_service.dart';
import 'package:flashbyte/app/app_settings.dart';
import 'package:flashbyte/l10n/app_localizations.dart';
import 'package:flashbyte/services/security/trusted_devices_service.dart';
import 'package:flashbyte/services/transfer/socket_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SettingsPage extends StatefulWidget {
  final bool locked;
  final Future<void> Function()? onServerSettingsChanged;

  /// 从“选择接收文件夹”弹窗进入时，把下载文件夹滚到屏幕底部并高亮。
  final bool highlightDownloadFolder;

  const SettingsPage({
    super.key,
    this.locked = false,
    this.onServerSettingsChanged,
    this.highlightDownloadFolder = false,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final AppAppearanceController _appearanceController =
      AppAppearanceController.instance;
  final AppLocaleController _localeController = AppLocaleController.instance;

  final GlobalKey _downloadFolderKey = GlobalKey();
  bool _highlightDownloadFolder = false;

  bool _useTLS = true;
  bool _isLoading = true;
  late final TextEditingController _portController;
  late final FocusNode _portFocusNode;
  Timer? _portSaveDebounce;

  /// 下载目录的完整路径，用于设置页换行显示。
  String _downloadDirectoryDisplay = '';

  @override
  void initState() {
    super.initState();
    _portController = TextEditingController();
    _portFocusNode = FocusNode();
    _portFocusNode.addListener(_handlePortFocusChange);
    _loadSettings();
    unawaited(TrustedDevicesService.instance.load());
  }

  @override
  void dispose() {
    _portSaveDebounce?.cancel();
    _portFocusNode
      ..removeListener(_handlePortFocusChange)
      ..dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final port = await AppSettings.getPort();
    final downloadDirectory = await AppSettings.getDownloadDirectory();
    if (!mounted) return;
    setState(() {
      _useTLS = prefs.getBool(AppSettings.useTlsKey) ?? true;
      _portController.text = port.toString();
      _downloadDirectoryDisplay =
          AppSettings.formatDownloadDirectoryForDisplay(downloadDirectory);
      _isLoading = false;
    });
    if (widget.highlightDownloadFolder) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _revealDownloadFolder();
      });
    }
  }

  void _revealDownloadFolder() {
    if (!mounted) return;
    final targetContext = _downloadFolderKey.currentContext;
    if (targetContext != null) {
      unawaited(
        Scrollable.ensureVisible(
          targetContext,
          // 接近底部但留一点空白，避免高亮框正好压到屏幕边缘。
          alignment: 0.96,
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOutCubic,
        ),
      );
    }
    setState(() => _highlightDownloadFolder = true);
  }

  Future<void> _toggleTLS(bool value) async {
    if (widget.locked) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;

    final l10n = AppLocalizations.of(context);

    if (_useTLS && !value) {
      final dontShowAgain = prefs.getBool('dontShowTLSDialog') ?? false;
      if (!dontShowAgain) {
        bool dontShowChecked = false;
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (ctx, setDialogState) => AlertDialog(
              title: Row(
                spacing: 10,
                children: [
                  Icon(
                    Icons.info_rounded,
                    color: Theme.of(ctx).colorScheme.primary,
                  ),
                  Text(AppLocalizations.of(ctx).tlsDialogTitle),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10,
                children: [
                  Text(AppLocalizations.of(ctx).tlsDialogContent),
                  CheckboxListTile(
                    value: dontShowChecked,
                    onChanged: (v) =>
                        setDialogState(() => dontShowChecked = v!),
                    title: Text(AppLocalizations.of(ctx).doNotShowAgain),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(AppLocalizations.of(ctx).continueText),
                ),
              ],
            ),
          ),
        );

        if (proceed != true) return;
        if (dontShowChecked) await prefs.setBool('dontShowTLSDialog', true);
      }
    }

    await prefs.setBool(AppSettings.useTlsKey, value);
    setState(() {
      _useTLS = value;
    });
    await widget.onServerSettingsChanged?.call();
    // 避免未使用变量警告
    // ignore: unnecessary_statements
    l10n;
  }

  void _handlePortFocusChange() {
    if (!_portFocusNode.hasFocus) {
      _savePort();
    }
  }

  Future<void> _savePort() async {
    _portSaveDebounce?.cancel();
    if (widget.locked) {
      return;
    }

    final portText = _portController.text.trim();
    if (portText.isEmpty) {
      _portController.text = (await AppSettings.getPort()).toString();
      return;
    }

    final port = int.tryParse(portText);
    if (port == null || port < 1 || port > 65535) {
      _portController.text = (await AppSettings.getPort()).toString();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).portRangeError),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final previousPort = await AppSettings.getPort();
    await AppSettings.setPort(port);
    _portController.text = port.toString();
    if (port != previousPort) {
      await widget.onServerSettingsChanged?.call();
    }
  }

  void _schedulePortSave(String value) {
    _portSaveDebounce?.cancel();
    if (value.isEmpty) {
      return;
    }
    _portSaveDebounce = Timer(
      const Duration(milliseconds: 500),
      _savePort,
    );
  }

  Future<void> _pickDownloadDirectory() async {
    if (widget.locked) {
      return;
    }

    if (Theme.of(context).platform == TargetPlatform.android) {
      final currentDirectory = await AppSettings.getDownloadDirectory();
      final pickedDirectory = await AndroidSafService.pickDirectory(
        initialUri: AndroidSafService.isTreeUri(currentDirectory)
            ? currentDirectory
            : null,
      );
      if (!mounted || pickedDirectory == null) {
        return;
      }

      final targetDirectory = pickedDirectory.uri;
      await AppSettings.setDownloadDirectory(targetDirectory);
      SocketService.instance.setDownloadDirectory(targetDirectory);
      if (!mounted) return;
      setState(() {
        _downloadDirectoryDisplay =
            AppSettings.formatDownloadDirectoryForDisplay(targetDirectory);
        _highlightDownloadFolder = false;
      });
      return;
    }

    final pickedFolder = await FastFilePicker.pickFolder(
      writePermission: true,
    );
    if (!mounted || pickedFolder == null) {
      return;
    }

    final folderPath = pickedFolder.path;
    if (folderPath == null || folderPath.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).folderUnavailable),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    await AppSettings.setDownloadDirectory(folderPath);
    SocketService.instance.setDownloadDirectory(folderPath);
    if (!mounted) return;
    setState(() {
      _downloadDirectoryDisplay =
          AppSettings.formatDownloadDirectoryForDisplay(folderPath);
      _highlightDownloadFolder = false;
    });
  }

  Future<void> _toggleDynamicColors(bool value) async {
    await _appearanceController.setUseDynamicColors(value);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _selectPrimaryColor(String colorName) async {
    if (_appearanceController.useDynamicColors) {
      return;
    }
    await _appearanceController.setPrimaryColorName(colorName);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _setThemeMode(ThemeMode mode) async {
    await _appearanceController.setThemeMode(mode);
    if (!mounted) return;
    setState(() {});
  }

  String _themeLabel(AppLocalizations l10n, ThemeMode mode) {
    return switch (mode) {
      ThemeMode.light => l10n.themeLight,
      ThemeMode.dark => l10n.themeDark,
      ThemeMode.system => l10n.themeSystem,
    };
  }

  Future<void> _setLanguage(String code) async {
    await _localeController.setLanguage(code);
    if (!mounted) return;
    setState(() {});
  }

  String _languageLabel(AppLocalizations l10n, String code) {
    switch (code) {
      case 'zh':
        return l10n.languageChinese;
      case 'en':
        return l10n.languageEnglish;
      default:
        return l10n.languageSystem;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.settings),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Text(
                    l10n.appearance,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                ListTile(
                  title: Text(l10n.theme),
                  subtitle: Text(
                    _themeLabel(l10n, _appearanceController.themeMode),
                  ),
                  trailing: DropdownButton<ThemeMode>(
                    value: _appearanceController.themeMode,
                    onChanged: _appearanceController.isAmoled
                        ? null
                        : (mode) {
                            if (mode != null) {
                              _setThemeMode(mode);
                            }
                          },
                    items: [
                      DropdownMenuItem(
                        value: ThemeMode.system,
                        child: Text(l10n.themeSystem),
                      ),
                      DropdownMenuItem(
                        value: ThemeMode.light,
                        child: Text(l10n.themeLight),
                      ),
                      DropdownMenuItem(
                        value: ThemeMode.dark,
                        child: Text(l10n.themeDark),
                      ),
                    ],
                  ),
                ),
                ListTile(
                  title: Text(l10n.dynamicColors),
                  subtitle: Text(l10n.dynamicColorsSubtitle),
                  trailing: _SettingsToggle(
                    value: _appearanceController.useDynamicColors,
                    onChanged: _appearanceController.isAmoled
                        ? null
                        : _toggleDynamicColors,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: AppSettings.primaryColorOptions.entries.map((
                      entry,
                    ) {
                      final isSelected =
                          _appearanceController.primaryColorName == entry.key;
                      final isAmoledEntry = entry.key == 'amoled';
                      return ChoiceChip(
                        label: Text(
                          isAmoledEntry ? l10n.amoled : _capitalize(entry.key),
                        ),
                        selected: isSelected,
                        onSelected: _appearanceController.useDynamicColors
                            ? null
                            : (_) => _selectPrimaryColor(entry.key),
                        avatar: isAmoledEntry
                            ? Container(
                                width: 16,
                                height: 16,
                                decoration: BoxDecoration(
                                  color: Colors.black,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white,
                                    width: 1.5,
                                  ),
                                ),
                              )
                            : CircleAvatar(
                                backgroundColor: entry.value,
                                radius: 8,
                              ),
                      );
                    }).toList(),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Text(
                    l10n.language,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                ListTile(
                  title: Text(l10n.language),
                  subtitle: Text(
                    _languageLabel(l10n, _localeController.languageCode),
                  ),
                  trailing: DropdownButton<String>(
                    value: _localeController.languageCode,
                    onChanged: (value) {
                      if (value != null) {
                        _setLanguage(value);
                      }
                    },
                    items: [
                      DropdownMenuItem(
                        value: 'system',
                        child: Text(l10n.languageSystem),
                      ),
                      DropdownMenuItem(
                        value: 'zh',
                        child: Text(l10n.languageChinese),
                      ),
                      DropdownMenuItem(
                        value: 'en',
                        child: Text(l10n.languageEnglish),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Text(
                    l10n.connection,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                ListTile(
                  title: Text(l10n.tlsEncryption),
                  subtitle: Text(
                    widget.locked
                        ? l10n.disconnectBeforeTls
                        : l10n.tlsEncryptionSubtitle,
                  ),
                  trailing: _SettingsToggle(
                    value: _useTLS,
                    onChanged: widget.locked ? null : _toggleTLS,
                  ),
                ),
                ListTile(
                  title: Text(l10n.port),
                  subtitle: Text(
                    widget.locked
                        ? l10n.disconnectBeforePort
                        : l10n.portSubtitle,
                  ),
                  trailing: SizedBox(
                    width: 96,
                    child: TextField(
                      controller: _portController,
                      focusNode: _portFocusNode,
                      enabled: !widget.locked,
                      textAlign: TextAlign.end,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                      ],
                      onChanged: _schedulePortSave,
                      onSubmitted: (_) => _savePort(),
                      decoration: const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.downloadFolder,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.locked
                            ? l10n.disconnectBeforeFolder
                            : l10n.downloadFolderSubtitle,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),
                      AnimatedContainer(
                        key: _downloadFolderKey,
                        duration: const Duration(milliseconds: 250),
                        decoration: BoxDecoration(
                          color: _highlightDownloadFolder
                              ? Theme.of(context).colorScheme.primaryContainer
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(14),
                          border: _highlightDownloadFolder
                              ? Border.all(
                                  color: Theme.of(context).colorScheme.primary,
                                  width: 1.5,
                                )
                              : null,
                        ),
                        child: InkWell(
                          onTap: widget.locked
                              ? null
                              : _pickDownloadDirectory,
                          borderRadius: BorderRadius.circular(12),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: widget.locked
                                    ? Theme.of(context).disabledColor
                                    : Theme.of(context).colorScheme.outline,
                              ),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Text(
                                    _downloadDirectoryDisplay.isEmpty
                                        ? l10n.chooseDownloadFolderHint
                                        : _downloadDirectoryDisplay.replaceAll(
                                            '/',
                                            '/\u200B',
                                          ),
                                    softWrap: true,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          color: widget.locked
                                              ? Theme.of(
                                                  context,
                                                ).disabledColor
                                              : null,
                                        ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Icon(
                                  Icons.folder_open_rounded,
                                  color: widget.locked
                                      ? Theme.of(context).disabledColor
                                      : Theme.of(context).colorScheme.primary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Text(
                    l10n.trustedDevices,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                  child: Text(
                    l10n.trustedDevicesDescription,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                ValueListenableBuilder<List<TrustedDevice>>(
                  valueListenable:
                      TrustedDevicesService.instance.devicesNotifier,
                  builder: (context, trustedDevices, _) {
                    if (trustedDevices.isEmpty) {
                      return ListTile(
                        leading: const Icon(Icons.shield_outlined),
                        title: Text(l10n.noTrustedDevices),
                        subtitle: Text(l10n.noTrustedDevicesSubtitle),
                      );
                    }
                    return Column(
                      children: [
                        for (final device in trustedDevices)
                          ListTile(
                            leading: const Icon(Icons.verified_user_rounded),
                            title: Text(
                              device.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              device.fingerprint.length > 16
                                  ? '${device.fingerprint.substring(0, 16)}…'
                                  : device.fingerprint,
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: IconButton(
                              tooltip: l10n.removeTrustedDevice,
                              onPressed: () => unawaited(
                                TrustedDevicesService.instance.removeTrusted(
                                  device.fingerprint,
                                ),
                              ),
                              icon: const Icon(Icons.delete_outline_rounded),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
    );
  }

  String _capitalize(String value) {
    if (value.isEmpty) {
      return value;
    }
    return "${value[0].toUpperCase()}${value.substring(1)}";
  }
}

class _SettingsToggle extends StatelessWidget {
  const _SettingsToggle({
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    if (!MediaQuery.disableAnimationsOf(context)) {
      return Switch(
        value: value,
        onChanged: onChanged,
      );
    }

    final colorScheme = Theme.of(context).colorScheme;
    final enabled = onChanged != null;
    final background = value
        ? colorScheme.primary
        : colorScheme.surfaceContainerHighest;
    final foreground = value
        ? colorScheme.onPrimary
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      toggled: value,
      enabled: enabled,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: enabled ? () => onChanged!(!value) : null,
        child: Container(
          width: 52,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: enabled
                ? background
                : colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: value
                  ? Colors.transparent
                  : colorScheme.outlineVariant.withValues(alpha: 0.8),
            ),
          ),
          child: Icon(
            value ? Icons.check_rounded : Icons.close_rounded,
            size: 18,
            color: enabled
                ? foreground
                : colorScheme.onSurfaceVariant.withValues(alpha: 0.45),
          ),
        ),
      ),
    );
  }
}
