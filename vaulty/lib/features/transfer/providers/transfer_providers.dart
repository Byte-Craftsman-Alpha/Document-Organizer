import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';
import '../data/capability_cache.dart';
import '../data/lan_discovery.dart';
import '../data/usb_transport.dart';
import '../domain/capability_detector.dart';
import '../domain/transfer_models.dart';

class TransferConfig {
  const TransferConfig({
    this.wifiEnabled = true,
    this.usbEnabled = true,
    this.internetEnabled = false,
    this.bluetoothEnabled = false,
    this.parallelStreamsPerLink = 4,
    this.hedgingEnabled = true,
    this.maxInFlightMb = 16,
    this.turboWireSpeed = true,
    this.autoCompress = true,
  });

  final bool wifiEnabled;
  final bool usbEnabled;
  final bool internetEnabled;
  final bool bluetoothEnabled;
  final int parallelStreamsPerLink;
  final bool hedgingEnabled;
  final int maxInFlightMb;
  /// Authenticates handshake/manifest with X25519 + AES-256-GCM + SAS PIN,
  /// then streams checksum-verified chunks at full hardware wire speed.
  final bool turboWireSpeed;
  /// Adaptively compresses compressible chunks (skips media/archives automatically).
  final bool autoCompress;

  Set<TransferMedium> get enabledMediums => {
    if (wifiEnabled) TransferMedium.wifi,
    if (usbEnabled) TransferMedium.usb,
    if (internetEnabled) TransferMedium.internet,
    if (bluetoothEnabled) TransferMedium.bluetooth,
  };

  TransferConfig copyWith({
    bool? wifiEnabled,
    bool? usbEnabled,
    bool? internetEnabled,
    bool? bluetoothEnabled,
    int? parallelStreamsPerLink,
    bool? hedgingEnabled,
    int? maxInFlightMb,
    bool? turboWireSpeed,
    bool? autoCompress,
  }) => TransferConfig(
    wifiEnabled: wifiEnabled ?? this.wifiEnabled,
    usbEnabled: usbEnabled ?? this.usbEnabled,
    internetEnabled: internetEnabled ?? this.internetEnabled,
    bluetoothEnabled: bluetoothEnabled ?? this.bluetoothEnabled,
    parallelStreamsPerLink:
        parallelStreamsPerLink ?? this.parallelStreamsPerLink,
    hedgingEnabled: hedgingEnabled ?? this.hedgingEnabled,
    maxInFlightMb: maxInFlightMb ?? this.maxInFlightMb,
    turboWireSpeed: turboWireSpeed ?? this.turboWireSpeed,
    autoCompress: autoCompress ?? this.autoCompress,
  );
}

final transferConfigProvider = StateProvider<TransferConfig>(
  (ref) => const TransferConfig(),
);

final transferDeviceIdProvider = Provider<String>((ref) => const Uuid().v4());

final transferSnapshotProvider = StateProvider<TransferSnapshot>(
  (ref) => const TransferSnapshot(),
);

final localAddressesProvider = FutureProvider<Map<String, List<String>>>(
  (ref) async => {
    'lan': await UsbTransportHelper.detectLanAddresses(),
    'usb': await UsbTransportHelper.detectUsbAddresses(),
  },
);

final localCapabilitiesProvider = FutureProvider<DeviceCapabilities>(
  (ref) => CapabilityCache.loadOrDetect(),
);

final lanDiscoveryProvider = Provider<LanDiscovery>((ref) {
  final discovery = LanDiscovery();
  ref.onDispose(discovery.dispose);
  return discovery;
});

final discoveredPeersProvider = StreamProvider<List<TransferPeer>>((ref) {
  final discovery = ref.watch(lanDiscoveryProvider);
  return discovery.peers;
});
