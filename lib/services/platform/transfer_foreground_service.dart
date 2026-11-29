import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Keeps the process alive while a file transfer is running on Android.
///
/// Without a foreground service Android is free to freeze or kill the process
/// as soon as the activity is not visible, even when the battery optimisation
/// exemption is granted. The service is started when a transfer request arrives
/// and stopped when the last request finishes or the connection ends.
class TransferForegroundService {
  TransferForegroundService._();

  static const MethodChannel _channel = MethodChannel(
    'flashbyte/foreground_service',
  );

  /// Starts the service and reports whether Android accepted the request.
  ///
  /// A `false` result means the service is not running, usually because a
  /// background start was rejected. The caller can retry once the app becomes
  /// visible again.
  static Future<bool> start() async {
    if (!Platform.isAndroid) {
      return false;
    }
    try {
      final started = await _channel.invokeMethod<bool>('start');
      return started ?? false;
    } on MissingPluginException {
      // Older installation without the native service.
      debugPrint('[FGS] foreground service channel is missing');
      return false;
    } on PlatformException catch (error) {
      debugPrint('[FGS] start failed: ${error.code} ${error.message}');
      return false;
    }
  }

  static Future<void> stop() async {
    if (!Platform.isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Nothing to stop.
    } on PlatformException catch (error) {
      debugPrint('[FGS] stop failed: ${error.code} ${error.message}');
    }
  }
}
