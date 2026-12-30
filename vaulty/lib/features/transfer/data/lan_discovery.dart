import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../domain/transfer_models.dart';

/// Zero-config LAN peer discovery using UDP broadcast beacons.
/// Advertises whether this device is actively waiting to receive files so
/// senders automatically see ready receivers first.
class LanDiscovery {
  static const discoveryPort = 45788;
  static const defaultTransferPort = 45789;
  static const _magic = 'vaulty-peer-v1';

  RawDatagramSocket? _socket;
  Timer? _beaconTimer;
  final _peers = <String, TransferPeer>{};
  final _controller = StreamController<List<TransferPeer>>.broadcast();
  bool _isReceiving = false;
  double? _maxEstimatedMbps;
  bool _hasUsb3 = false;
  int? _cpuCores;
  String? _localId;
  String? _localName;
  int _transferPort = defaultTransferPort;
  Set<TransferMedium> _mediums = const {TransferMedium.wifi};

  Stream<List<TransferPeer>> get peers => _controller.stream;

  /// Returns peers sorted with actively-receiving devices first, then by name.
  List<TransferPeer> get currentPeers {
    final list = _peers.values.toList();
    list.sort((a, b) {
      if (a.isReceiving != b.isReceiving) {
        return a.isReceiving ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return list;
  }

  /// Immediately updates the receiving flag and broadcasts a fresh beacon.
  void setReceiving(bool value) {
    _isReceiving = value;
    _sendBeacon();
  }

  void _sendBeacon() {
    if (_socket == null || _localId == null) return;
    final payload = utf8.encode(
      jsonEncode({
        'magic': _magic,
        'id': _localId,
        'name': _localName ?? 'Vaulty device',
        'port': _transferPort,
        'receiving': _isReceiving,
        'maxMbps': _maxEstimatedMbps,
        'usb3': _hasUsb3,
        'cores': _cpuCores,
        'mediums': _mediums.map((m) => m.name).toList(),
      }),
    );
    try {
      _socket!.send(
        payload,
        InternetAddress('255.255.255.255'),
        discoveryPort,
      );
    } catch (_) {}
  }

  Future<void> start({
    required String localId,
    required String localName,
    required int transferPort,
    required Set<TransferMedium> mediums,
    bool isReceiving = false,
    double? maxEstimatedMbps,
    bool hasUsb3 = false,
    int? cpuCores,
  }) async {
    stop();
    _localId = localId;
    _localName = localName;
    _transferPort = transferPort;
    _mediums = mediums;
    _isReceiving = isReceiving;
    _maxEstimatedMbps = maxEstimatedMbps;
    _hasUsb3 = hasUsb3;
    _cpuCores = cpuCores;
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _socket!.broadcastEnabled = true;
      _socket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _socket?.receive();
        if (dg == null) return;
        try {
          final map =
              jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          if (map['magic'] != _magic) return;
          final peerId = map['id'] as String?;
          if (peerId == null || peerId == localId) return;
          final peer = TransferPeer(
            id: peerId,
            name: (map['name'] as String?) ?? 'Vaulty device',
            host: dg.address.address,
            port: (map['port'] as int?) ?? defaultTransferPort,
            isReceiving: map['receiving'] == true,
            maxEstimatedMbps: (map['maxMbps'] as num?)?.toDouble(),
            hasUsb3: map['usb3'] == true,
            cpuCores: map['cores'] as int?,
            mediums: ((map['mediums'] as List<dynamic>?) ?? const ['wifi'])
                .map(
                  (n) => TransferMedium.values.firstWhere(
                    (m) => m.name == n,
                    orElse: () => TransferMedium.wifi,
                  ),
                )
                .toSet(),
            lastSeen: DateTime.now(),
          );
          _peers[peer.id] = peer;
          _pruneAndEmit();
        } catch (_) {}
      });

      _sendBeacon();
      _beaconTimer = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) {
          _sendBeacon();
          _pruneAndEmit();
        },
      );
    } catch (_) {
      // Discovery is best-effort; manual IP:port / QR remains available.
    }
  }

  void _pruneAndEmit() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 8));
    _peers.removeWhere((_, p) => p.lastSeen.isBefore(cutoff));
    if (!_controller.isClosed) {
      _controller.add(currentPeers);
    }
  }

  void stop() {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _socket?.close();
    _socket = null;
  }

  void dispose() {
    stop();
    _controller.close();
  }
}
