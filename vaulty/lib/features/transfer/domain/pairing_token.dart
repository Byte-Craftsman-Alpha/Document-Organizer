import 'dart:convert';
import 'dart:math';

/// Short-lived, authenticated DS1 session pairing descriptor encoded as a
/// shareable `vaulty://ds1?...` URI (ready for QR rendering or copy/paste).
/// Contains NO permanent credentials or sensitive hardware identifiers.
class PairingToken {
  const PairingToken({
    required this.version,
    required this.sessionId,
    required this.host,
    required this.port,
    required this.expiresAtMs,
    required this.authNonce,
    this.deviceName,
    this.apSsid,
    this.apPassword,
  });

  static const scheme = 'vaulty';
  static const hostTag = 'ds1';
  static const defaultTtl = Duration(minutes: 3);

  final int version;
  final String sessionId;
  final String host;
  final int port;
  final int expiresAtMs;
  final String authNonce;
  final String? deviceName;
  final String? apSsid;
  final String? apPassword;

  bool get isExpired => DateTime.now().millisecondsSinceEpoch >= expiresAtMs;

  static PairingToken create({
    required String host,
    required int port,
    String? deviceName,
    String? apSsid,
    String? apPassword,
    Duration ttl = defaultTtl,
  }) {
    final rng = Random.secure();
    String hex(int bytes) => List.generate(
      bytes,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return PairingToken(
      version: 1,
      sessionId: hex(16),
      host: host,
      port: port,
      expiresAtMs: DateTime.now().add(ttl).millisecondsSinceEpoch,
      authNonce: hex(16),
      deviceName: deviceName,
      apSsid: apSsid,
      apPassword: apPassword,
    );
  }

  String toUriString() => Uri(
    scheme: scheme,
    host: hostTag,
    queryParameters: {
      'v': '$version',
      'sid': sessionId,
      'ip': host,
      'p': '$port',
      'exp': '$expiresAtMs',
      'n': authNonce,
      if (deviceName != null && deviceName!.isNotEmpty) 'name': deviceName!,
      if (apSsid != null && apSsid!.isNotEmpty) 'ssid': apSsid!,
      if (apPassword != null && apPassword!.isNotEmpty) 'psk': apPassword!,
    },
  ).toString();

  static PairingToken? tryParse(String raw) {
    try {
      final uri = Uri.parse(raw.trim());
      if (uri.scheme != scheme || uri.host != hostTag) return null;
      final q = uri.queryParameters;
      final v = int.tryParse(q['v'] ?? '') ?? -1;
      final sid = q['sid'] ?? '';
      final ip = q['ip'] ?? '';
      final port = int.tryParse(q['p'] ?? '') ?? -1;
      final exp = int.tryParse(q['exp'] ?? '') ?? -1;
      final n = q['n'] ?? '';
      if (v != 1 || sid.length < 16 || ip.isEmpty || port <= 0 || port > 65535 || exp <= 0 || n.length < 16) {
        return null;
      }
      return PairingToken(
        version: v,
        sessionId: sid,
        host: ip,
        port: port,
        expiresAtMs: exp,
        authNonce: n,
        deviceName: q['name'],
        apSsid: q['ssid'],
        apPassword: q['psk'],
      );
    } catch (_) {
      return null;
    }
  }

  /// Convenience human-readable JSON for diagnostics/QR preview.
  String toDebugJson() => jsonEncode({
    'v': version,
    'sid': sessionId,
    'host': host,
    'port': port,
    'exp': expiresAtMs,
    'device': deviceName,
  });
}
