import 'dart:io';
import '../data/local_ap_bridge.dart';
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
    this.usbVersion = 'USB 2.0',
    this.wifiStandard = 'Wi-Fi',
    this.wifiLinkMbps = 0,
    this.wifiFreqMhz = 0,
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
  final String usbVersion;
  final String wifiStandard;
  final int wifiLinkMbps;
  final int wifiFreqMhz;

  Map<String, dynamic> toJson() => {
    'os': osName,
    'cores': cpuCores,
    'usb3': hasUsb3,
    'usbVersion': usbVersion,
    'wifiStandard': wifiStandard,
    'wifiLinkMbps': wifiLinkMbps,
    'wifiFreqMhz': wifiFreqMhz,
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
            !name.contains('ccmni') &&
            !name.contains('p2p') &&
            !name.contains('tun') &&
            !name.contains('ipsec') &&
            !name.contains('docker') &&
            !name.contains('tailscale')) {
          lan.addAll(iface.addresses.map((a) => a.address));
        }
      }
    } catch (_) {}

    // Live USB generation & Wi-Fi standard detection across Android & Linux.
    var hasUsb3 = false;
    var usbVersion = 'USB 2.0';
    var wifiStandard = hasEthernet ? 'Ethernet' : 'Wi-Fi';
    var wifiLinkMbps = 0;
    var wifiFreqMhz = 0;

    if (Platform.isAndroid) {
      final hw = await LocalApBridge.detectHardware();
      if (hw != null) {
        usbVersion = (hw['usbVersion'] as String?) ?? usbVersion;
        final usbSpeed = (hw['usbSpeedMbps'] as int?) ?? 480;
        hasUsb3 = usbSpeed >= 5000;
        wifiStandard = (hw['wifiStandard'] as String?) ?? wifiStandard;
        wifiLinkMbps = (hw['wifiLinkMbps'] as int?) ?? 0;
        wifiFreqMhz = (hw['wifiFreqMhz'] as int?) ?? 0;
      }
    } else if (Platform.isLinux) {
      try {
        final usbDir = Directory('/sys/bus/usb/devices');
        if (await usbDir.exists()) {
          double bestSpeed = 0;
          await for (final entry in usbDir.list()) {
            final speedFile = File('${entry.path}/speed');
            if (await speedFile.exists()) {
              final raw = (await speedFile.readAsString()).trim();
              final speed = double.tryParse(raw) ?? 0;
              if (speed > bestSpeed) {
                bestSpeed = speed;
              }
            }
          }
          if (bestSpeed >= 20000) {
            hasUsb3 = true;
            usbVersion = 'USB 3.2 Gen 2x2';
          } else if (bestSpeed >= 10000) {
            hasUsb3 = true;
            usbVersion = 'USB 3.2 Gen 2';
          } else if (bestSpeed >= 5000) {
            hasUsb3 = true;
            usbVersion = 'USB 3.0';
          } else if (bestSpeed > 0) {
            usbVersion = 'USB 2.0';
          }
        }
      } catch (_) {}
    }

    final isWifi6 =
        wifiStandard.contains('Wi-Fi 6') || wifiStandard.contains('Wi-Fi 7');
    final isWifi5 = wifiStandard.contains('Wi-Fi 5') || wifiFreqMhz >= 5000;
    final double wifiRealMbps = hasEthernet
        ? 110.0
        : (wifiLinkMbps > 0
              ? (wifiLinkMbps * 0.55 / 8.0).clamp(3.0, 180.0)
              : (isWifi6
                    ? 120.0
                    : isWifi5
                    ? 38.0
                    : (lan.isNotEmpty ? (Platform.isAndroid ? 5.0 : 25.0) : 0.0)));
    final double usbRealMbps = hasUsb3
        ? (usbVersion.contains('3.2') ? 380.0 : 240.0)
        : (hasUsbLink ? 35.0 : 0.0);
    final double finalEst = (usbRealMbps + wifiRealMbps) > 0
        ? (usbRealMbps + wifiRealMbps)
        : 5.0;

    final int streams = hasUsb3 || hasEthernet || isWifi6
        ? (cores >= 4 ? 6 : 4)
        : (cores >= 4 ? 4 : 2);
    final int chunkBytes = hasUsb3 || isWifi6
        ? 8 * 1024 * 1024
        : (hasEthernet || isWifi5 ? 4 * 1024 * 1024 : 2 * 1024 * 1024);

    final method = hasUsb3 && lan.isNotEmpty
        ? '$usbVersion + $wifiStandard bonded'
        : hasUsb3
        ? '$usbVersion SuperSpeed'
        : hasUsbLink && lan.isNotEmpty
        ? '$usbVersion + $wifiStandard bonded'
        : hasEthernet
        ? 'Gigabit Ethernet LAN'
        : lan.isNotEmpty
        ? '$wifiStandard (${wifiFreqMhz >= 5000 ? '5 GHz' : 'LAN'})'
        : 'USB tunnel / Temp AP';

    final summary =
        '$method · ~$streams streams · ${chunkBytes ~/ (1024 * 1024)} MB chunks · est. ${finalEst.round()} MB/s';

    return DeviceCapabilities(
      osName: Platform.operatingSystem,
      cpuCores: cores,
      hasUsb3: hasUsb3,
      hasWifi6OrEthernet: hasEthernet || isWifi6,
      lanAddresses: lan,
      usbAddresses: usb,
      recommendedMethod: method,
      recommendedStreams: streams,
      recommendedChunkBytes: chunkBytes,
      estimatedMaxMbps: finalEst,
      summary: summary,
      usbVersion: usbVersion,
      wifiStandard: wifiStandard,
      wifiLinkMbps: wifiLinkMbps,
      wifiFreqMhz: wifiFreqMhz,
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
