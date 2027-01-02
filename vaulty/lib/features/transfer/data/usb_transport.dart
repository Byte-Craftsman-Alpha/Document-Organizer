import 'dart:io';

/// Detects active local network interfaces split by Wi-Fi / Ethernet vs USB tether (RNDIS/ECM).
class UsbTransportHelper {
  /// Default localhost port used with `adb reverse tcp:45789 tcp:45789` or `adb forward`.
  static const adbTunnelHost = '127.0.0.1';
  static const adbTunnelPort = 45789;

  /// Forwards an ephemeral Rust data-plane port over USB `adb reverse` (desktop only).
  /// Returns true if `adb reverse tcp:<port> tcp:<port>` succeeded.
  static Future<bool> ensureAdbReversePort(int port) async {
    if (port <= 0 || Platform.isAndroid || Platform.isIOS) return false;
    try {
      final res = await Process.run(
        'adb',
        ['reverse', 'tcp:$port', 'tcp:$port'],
      ).timeout(const Duration(milliseconds: 1500));
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Removes a temporary `adb reverse` mapping after a transfer finishes.
  static Future<void> removeAdbReversePort(int port) async {
    if (port <= 0 || port == adbTunnelPort || Platform.isAndroid || Platform.isIOS) {
      return;
    }
    try {
      await Process.run(
        'adb',
        ['reverse', '--remove', 'tcp:$port'],
      ).timeout(const Duration(milliseconds: 1200));
    } catch (_) {}
  }

  /// Forwards an ephemeral Rust data-plane port from desktop -> Android phone
  /// via `adb forward tcp:<port> tcp:<port>` (used when desktop sends to phone).
  static Future<bool> ensureAdbForwardPort(int port) async {
    if (port <= 0 || Platform.isAndroid || Platform.isIOS) return false;
    try {
      final res = await Process.run(
        'adb',
        ['forward', 'tcp:$port', 'tcp:$port'],
      ).timeout(const Duration(milliseconds: 1500));
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Removes a temporary `adb forward` mapping after a transfer finishes.
  static Future<void> removeAdbForwardPort(int port) async {
    if (port <= 0 || port == adbTunnelPort || Platform.isAndroid || Platform.isIOS) {
      return;
    }
    try {
      await Process.run(
        'adb',
        ['forward', '--remove', 'tcp:$port'],
      ).timeout(const Duration(milliseconds: 1200));
    } catch (_) {}
  }

  /// Returns IPv4 addresses belonging to USB tethering / RNDIS / CDC Ethernet interfaces.
  static Future<List<String>> detectUsbAddresses() async {
    final result = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (name.contains('usb') ||
            name.contains('rndis') ||
            name.contains('ncm') ||
            name.contains('ecm')) {
          for (final addr in iface.addresses) {
            result.add(addr.address);
          }
        }
      }
    } catch (_) {}
    return result;
  }

  /// Returns IPv4 addresses belonging to Wi-Fi / Ethernet LAN / hotspot AP interfaces.
  static Future<List<String>> detectLanAddresses() async {
    final result = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (!name.contains('usb') &&
            !name.contains('rndis') &&
            !name.contains('ncm') &&
            !name.contains('ecm') &&
            !name.contains('rmnet') &&
            !name.contains('ccmni') &&
            !name.contains('p2p') &&
            !name.contains('tun') &&
            !name.contains('ipsec') &&
            !name.contains('docker') &&
            !name.contains('tailscale')) {
          for (final addr in iface.addresses) {
            result.add(addr.address);
          }
        }
      }
    } catch (_) {}
    return result;
  }

  /// Picks the live host IPv4 address for QR pairing, never relying on stale
  /// cache or cellular `rmnet` interfaces. When a temporary AP is active,
  /// prefers the AP interface (`wlan1` / `ap0` / `swlan0` / `softap`).
  static Future<String> detectPreferredHost({bool preferAp = false}) async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? apIp;
      String? lanIp;
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (name.contains('rmnet') ||
            name.contains('ccmni') ||
            name.contains('tun') ||
            name.contains('ipsec') ||
            name.contains('docker') ||
            name.contains('tailscale') ||
            name.contains('usb') ||
            name.contains('rndis') ||
            name.contains('ncm') ||
            name.contains('ecm')) {
          continue;
        }
        if (iface.addresses.isEmpty) continue;
        final ip = iface.addresses.first.address;
        final isAp =
            name == 'wlan1' ||
            name == 'wlan2' ||
            name.startsWith('p2p') ||
            name.startsWith('ap') ||
            name.startsWith('swlan') ||
            name.contains('softap');
        if (isAp) {
          apIp ??= ip;
        } else if (name.startsWith('wlan') ||
            name.startsWith('wl') ||
            name.startsWith('eth') ||
            name.startsWith('en')) {
          lanIp ??= ip;
        } else {
          lanIp ??= ip;
        }
      }
      if (preferAp && apIp != null) return apIp;
      if (lanIp != null) return lanIp;
      if (apIp != null) return apIp;
    } catch (_) {}
    return preferAp ? '192.168.43.1' : '127.0.0.1';
  }
}
