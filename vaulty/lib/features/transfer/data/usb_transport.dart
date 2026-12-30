import 'dart:io';

/// Detects active local network interfaces split by Wi-Fi / Ethernet vs USB tether (RNDIS/ECM).
class UsbTransportHelper {
  /// Default localhost port used with `adb reverse tcp:45789 tcp:45789` or `adb forward`.
  static const adbTunnelHost = '127.0.0.1';
  static const adbTunnelPort = 45789;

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

  /// Returns IPv4 addresses belonging to Wi-Fi / Ethernet LAN interfaces.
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
            !name.contains('tun')) {
          for (final addr in iface.addresses) {
            result.add(addr.address);
          }
        }
      }
    } catch (_) {}
    return result;
  }
}
