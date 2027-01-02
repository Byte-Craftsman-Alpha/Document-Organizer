import 'dart:io';
import 'package:flutter/services.dart';

class LocalApInfo {
  const LocalApInfo({
    required this.active,
    this.ssid,
    this.password,
    this.mode,
    this.band,
    this.host,
    this.errorCode,
    this.errorMessage,
  });

  final bool active;
  final String? ssid;
  final String? password;
  /// 'p2p' (5 GHz Wi-Fi Direct Group Owner) | 'ap' (LocalOnlyHotspot fallback)
  final String? mode;
  final String? band;
  final String? host;
  /// 'CONFLICT' | 'PERMISSION_DENIED' | 'UNSUPPORTED' | 'ERROR'
  final String? errorCode;
  final String? errorMessage;
}

/// Bridges native temporary Wi-Fi Access Point (`LocalOnlyHotspot` on Android),
/// conflict detection, and direct OS settings launchers.
class LocalApBridge {
  static const _ch = MethodChannel('app.vaulty/ap');
  static void Function()? _onApLost;
  static void Function(int copied, int total, String name)? _onPickProgress;
  static bool _handlerInstalled = false;

  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'pickProgress') {
        final map = call.arguments as Map<dynamic, dynamic>?;
        if (map != null && _onPickProgress != null) {
          final copied = (map['copied'] as num?)?.toInt() ?? 0;
          final total = (map['total'] as num?)?.toInt() ?? -1;
          final name = map['name'] as String? ?? 'file';
          _onPickProgress!(copied, total, name);
        }
      } else if (call.method == 'apLost') {
        _onApLost?.call();
      }
    });
  }

  /// Registers a callback invoked if Android drops a bound temporary AP network.
  static void setOnApLost(void Function()? callback) {
    _onApLost = callback;
    if (Platform.isAndroid && callback != null) {
      _ensureHandler();
    }
  }

  static Future<LocalApInfo> startTemporaryAp() async {
    if (!Platform.isAndroid) {
      return const LocalApInfo(
        active: false,
        errorCode: 'UNSUPPORTED',
        errorMessage:
            'Automatic temporary AP is Android-only. Both devices can connect over shared Wi-Fi, USB, or system hotspot.',
      );
    }
    try {
      final res = await _ch.invokeMapMethod<String, dynamic>('startAp');
      if (res == null) {
        return const LocalApInfo(
          active: false,
          errorCode: 'ERROR',
          errorMessage: 'No response from Wi-Fi service.',
        );
      }
      if (res['ok'] == true) {
        return LocalApInfo(
          active: true,
          ssid: res['ssid'] as String?,
          password: res['password'] as String?,
          mode: res['mode'] as String?,
          band: res['band'] as String?,
          host: res['host'] as String?,
        );
      }
      return LocalApInfo(
        active: false,
        errorCode: res['code'] as String? ?? 'ERROR',
        errorMessage: res['message'] as String? ?? 'Could not start temporary AP.',
      );
    } on PlatformException catch (e) {
      return LocalApInfo(
        active: false,
        errorCode: e.code,
        errorMessage: e.message ?? 'Could not start temporary AP.',
      );
    }
  }

  static Future<void> stopTemporaryAp() async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('stopAp');
    } catch (_) {}
  }

  /// Connects sender to receiver's temporary AP via `WifiNetworkSpecifier` (Android 10+).
  static Future<bool> connectToAp({
    required String ssid,
    required String password,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _ch.invokeMethod<bool>('connectAp', {
        'ssid': ssid,
        'password': password,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Releases any bound temporary AP network so LAN / Manual / Drive calls route normally.
  static Future<void> disconnectFromAp() async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('disconnectAp');
    } catch (_) {}
  }

  /// Opens the relevant OS Wi-Fi / Hotspot / App Permissions settings page.
  static Future<void> openSettings(String kind) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('openSettings', {'kind': kind});
    } catch (_) {}
  }

  /// Queries live Android Wi-Fi standard (4/5/6/7), band, link speed, and USB controller speed.
  static Future<Map<String, dynamic>?> detectHardware() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _ch.invokeMapMethod<String, dynamic>('detectHardware');
    } catch (_) {
      return null;
    }
  }

  /// Shows or updates an ongoing foreground transfer progress notification on Android.
  static Future<void> updateTransferNotification({
    required String title,
    required String text,
    required int progress,
    required bool indeterminate,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('updateTransferNotif', {
        'title': title,
        'text': text,
        'progress': progress,
        'indeterminate': indeterminate,
      });
    } catch (_) {}
  }

  /// Replaces the foreground progress notification with a dismissible result summary.
  static Future<void> finishTransferNotification({
    required String title,
    required String text,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('finishTransferNotif', {
        'title': title,
        'text': text,
      });
    } catch (_) {}
  }

  static Future<void> clearTransferNotification() async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>('clearTransferNotif');
    } catch (_) {}
  }

  /// Zero-copy Android document picker returning real path in <10 ms for local files
  /// (even >1 GB), or streaming virtual cloud URIs with live progress callbacks.
  static Future<({String path, String name, int size, bool zeroCopy})?>
  pickFileFast({
    void Function(int copied, int total, String name)? onProgress,
  }) async {
    if (!Platform.isAndroid) return null;
    _ensureHandler();
    _onPickProgress = onProgress;
    try {
      final res = await _ch.invokeMapMethod<String, dynamic>('pickFileFast');
      if (res == null) return null;
      if (res['error'] != null) {
        throw PlatformException(
          code: 'PICK_ERROR',
          message: res['error'] as String,
        );
      }
      if (res['path'] == null) return null;
      return (
        path: res['path'] as String,
        name: res['name'] as String? ?? 'file',
        size: (res['size'] as num?)?.toInt() ?? 0,
        zeroCopy: res['zeroCopy'] == true,
      );
    } finally {
      _onPickProgress = null;
    }
  }
}
