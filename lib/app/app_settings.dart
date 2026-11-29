import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flashbyte/app/device_name.dart';
import 'package:flashbyte/services/platform/android_saf_service.dart';
import 'package:flashbyte_core/utils/device_name.dart';
import 'package:flutter/material.dart';
import 'package:external_path/external_path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class AppSettings {
  static const useTlsKey = 'useTLS';
  static const String portKey = 'connectionPort';
  static const String downloadDirectoryKey = 'downloadDirectory';
  static const String dynamicColorsEnabledKey = 'dynamicColorsEnabled';
  static const String primaryColorKey = 'primaryColor';
  static const String useDarkModeKey = 'useDarkMode';
  static const String themeModeKey = 'themeMode';
  static const String defaultThemeMode = 'system';
  static const String disableAnimationsKey = 'disableAnimations';
  static const String disableReceiveShapeAnimationKey =
      'disableReceiveShapeAnimation';
  static const String deviceNameKey = 'deviceName';
  static const String deviceIdKey = 'deviceId';
  static const String languageKey = 'language';
  static const String autoReceiveKey = 'autoReceive';
  static const String defaultLanguageCode = 'system';
  static const int defaultPort = 8050;
  static const String defaultPrimaryColorName = 'green';

  static const Map<String, MaterialColor> primaryColorOptions = {
    'red': Colors.red,
    'green': Colors.green,
    'blue': Colors.blue,
    'amber': Colors.amber,
    'pink': Colors.pink,
    'yellow': Colors.yellow,
    'teal': Colors.teal,
    'amoled': Colors.grey,
  };

  static Future<bool> getUseTls() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(useTlsKey) ?? true;
  }

  static Future<int> getPort() async {
    final prefs = await SharedPreferences.getInstance();
    final savedPort = prefs.getInt(portKey);
    if (savedPort == null || savedPort < 1 || savedPort > 65535) {
      return defaultPort;
    }
    return savedPort;
  }

  static Future<void> setPort(int port) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(portKey, port);
  }

  static Future<String> getDeviceModelName() async {
    final resolved = await DeviceName.resolveModelName(
      deviceInfo: DeviceInfoPlugin(),
    );
    if (resolved.isNotEmpty) {
      return resolved;
    }
    return DeviceName.fallbackFor(await getLanguage());
  }

  static Future<String> getDeviceName() async {
    final prefs = await SharedPreferences.getInstance();
    final savedName = DeviceNameRules.sanitize(
      prefs.getString(deviceNameKey) ?? '',
    );
    if (savedName.isNotEmpty) {
      return savedName;
    }

    // 没有自定义名称时使用本机名称（设备型号），不再自动生成随机名称。
    final modelName = await getDeviceModelName();
    await setDeviceName(modelName);
    return modelName;
  }

  static Future<void> setDeviceName(String name) async {
    final normalizedName = DeviceNameRules.sanitize(name);
    if (normalizedName.isEmpty) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(deviceNameKey, normalizedName);
  }

  static Future<String> getDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final savedId = prefs.getString(deviceIdKey);
    if (savedId != null && savedId.isNotEmpty) {
      return savedId;
    }

    final id = const Uuid().v4();
    await prefs.setString(deviceIdKey, id);
    return id;
  }

  static Future<String> getDownloadDirectory() async {
    final prefs = await SharedPreferences.getInstance();
    final savedDirectory = prefs.getString(downloadDirectoryKey);
    if (Platform.isAndroid) {
      // Android 只接受 SAF 目录。旧的普通路径（包括公共 Download 路径）
      // 不再使用，否则会静默回退到应用私有目录。
      if (savedDirectory != null &&
          savedDirectory.isNotEmpty &&
          AndroidSafService.isTreeUri(savedDirectory)) {
        return savedDirectory;
      }
      return '';
    }
    if (savedDirectory != null && savedDirectory.isNotEmpty) {
      return savedDirectory;
    }
    return getDefaultDownloadDirectory();
  }

  static Future<void> setDownloadDirectory(String path) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(downloadDirectoryKey, path);
  }

  static String formatDownloadDirectoryForDisplay(String path) {
    if (path.isEmpty) {
      return path;
    }
    if (AndroidSafService.isTreeUri(path)) {
      return AndroidSafService.formatTreeUriForFullPath(path);
    }
    return path;
  }

  static Future<String> getDefaultDownloadDirectory() async {
    if (Platform.isAndroid) {
      // Android 10 之前写公共 Downloads 需要存储权限；旧系统改用应用专属外部目录，
      // 避免默认路径写入失败后又被静默替换成应用私有目录。
      final androidInfo = await DeviceInfoPlugin().androidInfo;
      if (androidInfo.version.sdkInt < 29) {
        final appExternalDirectory = await getExternalStorageDirectory();
        if (appExternalDirectory != null) {
          return appExternalDirectory.path;
        }
      }
      return ExternalPath.getExternalStoragePublicDirectory(
        ExternalPath.DIRECTORY_DOWNLOAD,
      );
    }

    final downloadsDirectory = await getDownloadsDirectory();
    if (downloadsDirectory != null) {
      return downloadsDirectory.path;
    }

    final documentsDirectory = await getApplicationDocumentsDirectory();
    return documentsDirectory.path;
  }

  static Future<bool> getDynamicColorsEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(dynamicColorsEnabledKey) ?? false;
  }

  static Future<void> setDynamicColorsEnabled(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(dynamicColorsEnabledKey, value);
  }

  static Future<String> getPrimaryColorName() async {
    final prefs = await SharedPreferences.getInstance();
    final colorName = prefs.getString(primaryColorKey);
    if (colorName == null || !primaryColorOptions.containsKey(colorName)) {
      return defaultPrimaryColorName;
    }
    return colorName;
  }

  static Future<void> setPrimaryColorName(String colorName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(primaryColorKey, colorName);
  }

  static Future<String> getLanguage() async {
    final prefs = await SharedPreferences.getInstance();
    final code = prefs.getString(languageKey);
    if (code == 'zh' || code == 'en' || code == 'system') {
      return code!;
    }
    return defaultLanguageCode;
  }

  static Future<void> setLanguage(String code) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(languageKey, code);
  }

  static Future<bool> getAutoReceive() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(autoReceiveKey) ?? false;
  }

  static Future<void> setAutoReceive(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(autoReceiveKey, value);
  }

  static Future<String> getThemeMode() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(themeModeKey);
    if (saved != null &&
        (saved == 'system' || saved == 'light' || saved == 'dark')) {
      return saved;
    }
    // 旧版本只有布尔值：迁移成明确的浅色/深色；全新安装默认跟随系统。
    final legacyDarkMode = prefs.getBool(useDarkModeKey);
    if (legacyDarkMode != null) {
      return legacyDarkMode ? 'dark' : 'light';
    }
    return defaultThemeMode;
  }

  static Future<void> setThemeMode(String mode) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(themeModeKey, mode);
  }

  static Future<bool> getDisableAnimations() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(disableAnimationsKey) ?? false;
  }

  static Future<void> setDisableAnimations(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(disableAnimationsKey, value);
  }

  static Future<bool> getDisableReceiveShapeAnimation() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(disableReceiveShapeAnimationKey) ?? false;
  }

  static Future<void> setDisableReceiveShapeAnimation(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(disableReceiveShapeAnimationKey, value);
  }

  static MaterialColor getPrimaryColorByName(String colorName) {
    return primaryColorOptions[colorName] ??
        primaryColorOptions[defaultPrimaryColorName]!;
  }
}
