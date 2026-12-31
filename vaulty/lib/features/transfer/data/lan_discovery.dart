import 'dart:async';
import 'dart:convert';
import 'dart:io';
import '../domain/transfer_models.dart';

/// Zero-config LAN peer discovery using UDP broadcast beacons.
///
/// Designed for **on-demand Network Discovery** (zero background polling):
/// - Senders call [scanOnce] (default 4 seconds) when opening the screen or
///   tapping Refresh. After the window expires, the listening socket is closed
///   to free memory and battery.
/// - Receivers call [startReceivingBeacon] to broadcast availability strictly
///   while actively waiting to receive files, and [stopReceivingBeacon] as soon
///   as receiving is turned off.
class LanDiscovery {
  static const discoveryPort = 45788;
  static const defaultTransferPort = 45789;
  static const _magic = 'vaulty-peer-v1';

  RawDatagramSocket? _listenSocket;
  RawDatagramSocket? _beaconSocket;
  Timer? _beaconTimer;
  Timer? _scanTimer;
  bool _isScanning = false;
  bool _isReceiving = false;

  final _peers = <String, TransferPeer>{};
  final _controller = StreamController<List<TransferPeer>>.broadcast();
  final _scanningController = StreamController<bool>.broadcast();

  double? _maxEstimatedMbps;
  bool _hasUsb3 = false;
  int? _cpuCores;
  String? _localId;
  String? _localName;
  int _transferPort = defaultTransferPort;
  Set<TransferMedium> _mediums = const {TransferMedium.wifi};

  Stream<List<TransferPeer>> get peers => _controller.stream;
  Stream<bool> get scanning => _scanningController.stream;
  bool get isScanning => _isScanning;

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
    if (value) {
      _ensureBeaconActive();
    } else {
      stopReceivingBeacon();
    }
  }

  void _configureIdentity({
    required String localId,
    required String localName,
    required int transferPort,
    required Set<TransferMedium> mediums,
    double? maxEstimatedMbps,
    bool hasUsb3 = false,
    int? cpuCores,
  }) {
    _localId = localId;
    _localName = localName;
    _transferPort = transferPort;
    _mediums = mediums;
    _maxEstimatedMbps = maxEstimatedMbps;
    _hasUsb3 = hasUsb3;
    _cpuCores = cpuCores;
  }

  List<int> _encodeBeacon({bool probe = false}) => utf8.encode(
    jsonEncode({
      'magic': _magic,
      'id': _localId ?? 'probe',
      'name': _localName ?? 'Vaulty device',
      'port': _transferPort,
      'receiving': _isReceiving,
      'probe': probe,
      'maxMbps': _maxEstimatedMbps,
      'usb3': _hasUsb3,
      'cores': _cpuCores,
      'mediums': _mediums.map((m) => m.name).toList(),
    }),
  );

  void _sendPacket(RawDatagramSocket? sock, {bool probe = false}) {
    if (sock == null || _localId == null) return;
    try {
      sock.send(
        _encodeBeacon(probe: probe),
        InternetAddress('255.255.255.255'),
        discoveryPort,
      );
    } catch (_) {}
  }

  void _sendPacketTo(
    RawDatagramSocket? sock,
    InternetAddress target, {
    bool probe = false,
  }) {
    if (sock == null || _localId == null) return;
    try {
      sock.send(_encodeBeacon(probe: probe), target, discoveryPort);
    } catch (_) {}
  }

  /// Scans the LAN for [duration] (default 4s), sending discovery probes so
  /// active receivers reply immediately, then stops and closes the socket.
  Future<List<TransferPeer>> scanOnce({
    required String localId,
    required String localName,
    required int transferPort,
    required Set<TransferMedium> mediums,
    bool isReceiving = false,
    double? maxEstimatedMbps,
    bool hasUsb3 = false,
    int? cpuCores,
    Duration duration = const Duration(seconds: 4),
  }) async {
    _configureIdentity(
      localId: localId,
      localName: localName,
      transferPort: transferPort,
      mediums: mediums,
      maxEstimatedMbps: maxEstimatedMbps,
      hasUsb3: hasUsb3,
      cpuCores: cpuCores,
    );
    _isReceiving = isReceiving;

    _stopScanSocket();
    _peers.clear();
    _isScanning = true;
    if (!_scanningController.isClosed) _scanningController.add(true);
    if (!_controller.isClosed) _controller.add(const []);

    final completer = Completer<List<TransferPeer>>();
    try {
      _listenSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _listenSocket!.broadcastEnabled = true;
      _listenSocket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _listenSocket?.receive();
        if (dg == null) return;
        _handleIncomingDatagram(dg, localId);
      });

      // Broadcast probe immediately and once more at 1.2s for sleepy Wi-Fi radios.
      _sendPacket(_listenSocket, probe: true);
      Future<void>.delayed(const Duration(milliseconds: 1200), () {
        if (_isScanning) _sendPacket(_listenSocket, probe: true);
      });
    } catch (_) {
      // Discovery is best-effort; manual IP:port remains available.
    }

    _scanTimer = Timer(duration, () {
      _stopScanSocket();
      _isScanning = false;
      if (!_scanningController.isClosed) _scanningController.add(false);
      if (!_controller.isClosed) _controller.add(currentPeers);
      if (!completer.isCompleted) completer.complete(currentPeers);
    });

    return completer.future;
  }

  /// Keeps a lightweight beacon responder active ONLY while this device is
  /// waiting to receive files. Responds immediately to sender probes.
  Future<void> startReceivingBeacon({
    required String localId,
    required String localName,
    required int transferPort,
    required Set<TransferMedium> mediums,
    double? maxEstimatedMbps,
    bool hasUsb3 = false,
    int? cpuCores,
  }) async {
    _configureIdentity(
      localId: localId,
      localName: localName,
      transferPort: transferPort,
      mediums: mediums,
      maxEstimatedMbps: maxEstimatedMbps,
      hasUsb3: hasUsb3,
      cpuCores: cpuCores,
    );
    _isReceiving = true;
    await _ensureBeaconActive();
  }

  Future<void> _ensureBeaconActive() async {
    if (_beaconSocket != null) {
      _sendPacket(_beaconSocket);
      return;
    }
    try {
      _beaconSocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _beaconSocket!.broadcastEnabled = true;
      _beaconSocket!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _beaconSocket?.receive();
        if (dg == null || !_isReceiving) return;
        try {
          final map =
              jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          if (map['magic'] != _magic) return;
          if (map['id'] == _localId) return;
          // Reply directly to probe senders for instant discovery.
          if (map['probe'] == true) {
            _sendPacketTo(_beaconSocket, dg.address);
          }
        } catch (_) {}
      });
      _sendPacket(_beaconSocket);
      _beaconTimer?.cancel();
      _beaconTimer = Timer.periodic(
        const Duration(milliseconds: 2500),
        (_) {
          if (_isReceiving) _sendPacket(_beaconSocket);
        },
      );
    } catch (_) {}
  }

  void stopReceivingBeacon() {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _beaconSocket?.close();
    _beaconSocket = null;
  }

  /// Backward-compatible helper used by CLI receivers.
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
    if (isReceiving) {
      await startReceivingBeacon(
        localId: localId,
        localName: localName,
        transferPort: transferPort,
        mediums: mediums,
        maxEstimatedMbps: maxEstimatedMbps,
        hasUsb3: hasUsb3,
        cpuCores: cpuCores,
      );
    } else {
      await scanOnce(
        localId: localId,
        localName: localName,
        transferPort: transferPort,
        mediums: mediums,
        isReceiving: false,
        maxEstimatedMbps: maxEstimatedMbps,
        hasUsb3: hasUsb3,
        cpuCores: cpuCores,
      );
    }
  }

  void _handleIncomingDatagram(Datagram dg, String localId) {
    try {
      final map = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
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
      if (!_controller.isClosed) {
        _controller.add(currentPeers);
      }
    } catch (_) {}
  }

  void _stopScanSocket() {
    _scanTimer?.cancel();
    _scanTimer = null;
    _listenSocket?.close();
    _listenSocket = null;
  }

  void stop() {
    _stopScanSocket();
    stopReceivingBeacon();
    _isScanning = false;
    if (!_scanningController.isClosed) _scanningController.add(false);
  }

  void dispose() {
    stop();
    _controller.close();
    _scanningController.close();
  }
}
