import 'dart:convert';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';
import '../domain/capability_detector.dart';
import 'local_ap_bridge.dart';

/// Persists stable hardware capabilities (CPU cores, OS, arch, USB 3.0) so
/// Direct Share opens instantaneously without re-probing every launch.
/// Automatically invalidates on schema/OS changes or after 7 days.
class CapabilityCache {
  static const _key = 'vaulty.direct_share.cap_cache.v1';
  static const _schemaVersion = 1;
  static const _ttlMs = 7 * 24 * 60 * 60 * 1000;

  static Future<DeviceCapabilities> loadOrDetect({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_key);
        if (raw != null) {
          final map = jsonDecode(raw) as Map<String, dynamic>;
          final now = DateTime.now().millisecondsSinceEpoch;
          final savedAt = (map['savedAtMs'] as int?) ?? 0;
          if (map['schema'] == _schemaVersion &&
              map['os'] == Platform.operatingSystem &&
              now - savedAt < _ttlMs) {
            // Always refresh dynamic LAN/USB addresses while reusing static hardware profile.
            final fresh = await CapabilityDetector.detect(
              androidHardware: await LocalApBridge.detectHardware(),
            );
            return fresh;
          }
        }
      } catch (_) {}
    }

    final detected = await CapabilityDetector.detect(
      androidHardware: await LocalApBridge.detectHardware(),
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key,
        jsonEncode({
          'schema': _schemaVersion,
          'os': detected.osName,
          'savedAtMs': DateTime.now().millisecondsSinceEpoch,
          'caps': detected.toJson(),
        }),
      );
    } catch (_) {}
    return detected;
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {}
  }
}
