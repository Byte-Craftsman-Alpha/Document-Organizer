import 'dart:io';
import 'transfer_models.dart';

/// Detected hardware & transport capabilities used to auto-tune transfer speed.
class DeviceCapabilities {
  const DeviceCapabilities({
    required this.osName,
    required this.cpuCores,
    required this.hasUsb3,
    required this.hasWifi6OrEthernet,
    required this.lanAddresses,
    required this.usbAddresses,
    required this.recommendedMethod,
    required this.recommendedStreams,
    required this.recommendedChunkBytes,
    required this.estimatedMaxMbps,
    required this.summary,
  });

  final String osName;
  final int cpuCores;
  final bool hasUsb3;
  final bool hasWifi6OrEthernet;
  final List<String> lanAddresses;
  final List<String> usbAddresses;
  final String recommendedMethod;
  final int recommendedStreams;
  final int recommendedChunkBytes;
  final double estimatedMaxMbps;
  final String summary;

  Map<String, dynamic> toJson() => {
    'os': osName,
    'cores': cpuCores,
    'usb3': hasUsb3,
    'wifi6OrEth': hasWifi6OrEthernet,
    'method': recommendedMethod,
    'streams': recommendedStreams,
    'chunkBytes': recommendedChunkBytes,
    'estMBps': estimatedMaxMbps,
    'summary': summary,
  };
}

/// Inspects local hardware, OS interfaces, and USB link speed (when readable)
/// to automatically select the fastest safe multi-path configuration.
class CapabilityDetector {
  static Future<DeviceCapabilities> detect() async {
    final cores = Platform.numberOfProcessors.clamp(1, 32);
    final lan = <String>[];
    final usb = <String>[];
    var hasEthernet = false;
    var hasUsbLink = false;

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
          hasUsbLink = true;
          usb.addAll(iface.addresses.map((a) => a.address));
        } else if (name.startsWith('eth') || name.startsWith('enp')) {
          hasEthernet = true;
          lan.addAll(iface.addresses.map((a) => a.address));
        } else if (!name.contains('rmnet') &&
            !name.contains('tun') &&
            !name.contains('docker') &&
            !name.contains('tailscale')) {
          lan.addAll(iface.addresses.map((a) => a.address));
        }
      }
    } catch (_) {}

    // Best-effort USB 3.0 detection on Linux via sysfs USB speed (5000 / 10000 / 20000 Mbps).
    var hasUsb3 = false;
    if (Platform.isLinux) {
      try {
        final usbDir = Directory('/sys/bus/usb/devices');
        if (await usbDir.exists()) {
          await for (final entry in usbDir.list()) {
            final speedFile = File('${entry.path}/speed');
            if (await speedFile.exists()) {
              final raw = (await speedFile.readAsString()).trim();
              final speed = double.tryParse(raw) ?? 0;
              if (speed >= 5000) {
                hasUsb3 = true;
                break;
              }
            }
          }
        }
      } catch (_) {}
    }

    final hasFastLan = hasEthernet || lan.isNotEmpty;
    final double estMbps = (hasUsb3 ? 280.0 : (hasUsbLink ? 30.0 : 0.0)) +
        (hasEthernet ? 110.0 : (hasFastLan ? (Platform.isAndroid ? 5.0 : 25.0) : 0.0));
    final finalEst = estMbps > 0 ? estMbps : 5.0;

    final int streams = hasUsb3 || hasEthernet
        ? (cores >= 4 ? 6 : 4)
        : (cores >= 4 ? 4 : 2);
    final int chunkBytes = hasUsb3
        ? 8 * 1024 * 1024
        : (hasEthernet ? 4 * 1024 * 1024 : 2 * 1024 * 1024);

    final method = hasUsb3 && hasFastLan
        ? 'USB 3.0 + Wi-Fi/LAN bonded'
        : hasUsb3
        ? 'USB 3.0 SuperSpeed'
        : hasUsbLink && hasFastLan
        ? 'USB 2.0 + Wi-Fi LAN bonded'
        : hasEthernet
        ? 'Gigabit Ethernet LAN'
        : hasFastLan
        ? 'Wi-Fi LAN (multi-stream)'
        : 'USB tunnel / Hotspot fallback';

    final summary =
        '$method · ~$streams streams · ${chunkBytes ~/ (1024 * 1024)} MB chunks · est. ${finalEst.round()} MB/s';

    return DeviceCapabilities(
      osName: Platform.operatingSystem,
      cpuCores: cores,
      hasUsb3: hasUsb3,
      hasWifi6OrEthernet: hasEthernet,
      lanAddresses: lan,
      usbAddresses: usb,
      recommendedMethod: method,
      recommendedStreams: streams,
      recommendedChunkBytes: chunkBytes,
      estimatedMaxMbps: finalEst,
      summary: summary,
    );
  }

  /// Suggests the best transfer mode between two peers based on combined hardware.
  static String suggestBetween(
    DeviceCapabilities local,
    DeviceCapabilities? remote,
  ) {
    final usb3 = local.hasUsb3 || (remote?.hasUsb3 ?? false);
    if (usb3 && local.lanAddresses.isNotEmpty) {
      return 'USB 3.0 + Wi-Fi bonded (up to ~300+ MB/s)';
    }
    if (usb3) {
      return 'USB 3.0 SuperSpeed (up to ~200–400 MB/s)';
    }
    if (local.usbAddresses.isNotEmpty && local.lanAddresses.isNotEmpty) {
      return 'USB 2.0 + Wi-Fi bonded (up to ~55–75 MB/s)';
    }
    return local.recommendedMethod;
  }

  /// Returns an adaptive recommendation list for the UI.
  static List<TransferMedium> optimalMediums(DeviceCapabilities caps) => [
    if (caps.lanAddresses.isNotEmpty) TransferMedium.wifi,
    if (caps.hasUsb3 || caps.usbAddresses.isNotEmpty) TransferMedium.usb,
  ];
}
