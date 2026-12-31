import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/app_widgets.dart';
import '../data/capability_cache.dart';
import '../data/lan_discovery.dart';
import '../data/usb_transport.dart';
import '../domain/capability_detector.dart';
import '../domain/pairing_token.dart';
import '../domain/transfer_models.dart';
import '../engine/multipath_engine.dart';
import '../engine/transfer_transport.dart';
import '../providers/transfer_providers.dart';

enum _ShareMode { landing, receive, send }

class TransferScreen extends ConsumerStatefulWidget {
  const TransferScreen({super.key});
  @override
  ConsumerState<TransferScreen> createState() => _TransferScreenState();
}

class _TransferScreenState extends ConsumerState<TransferScreen> {
  final hostCtrl = TextEditingController();
  final portCtrl = TextEditingController(
    text: '${LanDiscovery.defaultTransferPort}',
  );
  final pairCtrl = TextEditingController();

  _ShareMode _mode = _ShareMode.landing;
  MultiPathEngine? _activeSendEngine;
  MultiPathEngine? _activeReceiveEngine;
  ServerSocket? _receiverServer;
  PairingToken? _activePairingToken;
  bool receiving = false;
  bool scanning = false;
  double peakSpeedBps = 0;
  String? _resolvedDeviceName;
  Duration? _lastElapsed;
  (String host, int port)? _lastTarget;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadDeviceName());
  }

  @override
  void dispose() {
    _activeSendEngine?.cancel();
    _activeReceiveEngine?.cancel();
    _receiverServer?.close();
    ref.read(lanDiscoveryProvider).stop();
    hostCtrl.dispose();
    portCtrl.dispose();
    pairCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadDeviceName() async {
    if (Platform.isAndroid) {
      try {
        const ch = MethodChannel('app.vaulty/renewals');
        final model = await ch.invokeMethod<String>('deviceName');
        if (model != null && model.trim().isNotEmpty) {
          _resolvedDeviceName = model.trim();
          return;
        }
      } catch (_) {}
    }
    final host = Platform.localHostname.trim();
    _resolvedDeviceName = (host.isNotEmpty && host != 'localhost')
        ? host
        : '${Platform.operatingSystem.toUpperCase()} Device';
  }

  String _localDeviceName() {
    if (_resolvedDeviceName != null && _resolvedDeviceName!.isNotEmpty) {
      return _resolvedDeviceName!;
    }
    final host = Platform.localHostname.trim();
    if (host.isNotEmpty && host != 'localhost') return host;
    return '${Platform.operatingSystem.toUpperCase()} Device';
  }

  String _formatEta(double remainingBytes, double speedBps) {
    if (speedBps <= 0 || remainingBytes <= 0) return '—';
    final seconds = (remainingBytes / speedBps).ceil();
    if (seconds < 60) return '${seconds}s';
    final mins = seconds ~/ 60;
    final rem = seconds % 60;
    if (mins < 60) return '${mins}m ${rem}s';
    final hrs = mins ~/ 60;
    return '${hrs}h ${mins % 60}m';
  }

  String _stateLabel(TransferState state) => switch (state) {
    TransferState.idle => 'Idle',
    TransferState.scanning => 'Scanning…',
    TransferState.preparing => 'Preparing & chunking…',
    TransferState.waitingApproval => 'Waiting for receiver approval…',
    TransferState.transferring => 'Transferring chunks…',
    TransferState.reconstructing => 'Combining chunks…',
    TransferState.verifying => 'Verifying integrity…',
    TransferState.paused => 'Paused',
    TransferState.completed => 'Completed',
    TransferState.declined => 'Rejected by receiver',
    TransferState.failed => 'Failed',
    TransferState.cancelled => 'Cancelled',
  };

  StatusTone _stateTone(TransferState state) => switch (state) {
    TransferState.completed => StatusTone.healthy,
    TransferState.failed || TransferState.declined => StatusTone.danger,
    _ => StatusTone.neutral,
  };

  Future<Directory> _resolveOutputDir() async {
    if (Platform.isAndroid) {
      for (final candidate in const [
        '/storage/emulated/0/Download/VaultyReceived',
        '/storage/emulated/0/Android/data/app.vaulty.vaulty/files/VaultyReceived',
      ]) {
        try {
          final dir = Directory(candidate);
          await dir.create(recursive: true);
          final probe = File('$candidate/.write_test');
          await probe.writeAsString('ok', flush: true);
          await probe.delete();
          return dir;
        } catch (_) {}
      }
    }
    final envHome =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (envHome != null && envHome.isNotEmpty) {
      final dir = Directory(
        '$envHome${Platform.pathSeparator}Downloads${Platform.pathSeparator}VaultyReceived',
      );
      await dir.create(recursive: true);
      return dir;
    }
    final fallback = Directory(
      '${Directory.systemTemp.path}${Platform.pathSeparator}vaulty-received',
    );
    await fallback.create(recursive: true);
    return fallback;
  }

  Future<void> _enterReceiveMode() async {
    setState(() => _mode = _ShareMode.receive);
    if (!receiving) {
      await _toggleReceive();
    }
  }

  Future<void> _enterSendMode() async {
    setState(() => _mode = _ShareMode.send);
    await _scanDevices();
  }

  void _backToLanding() {
    setState(() => _mode = _ShareMode.landing);
  }

  /// On-demand 4-second LAN scan. Never polls continuously in background.
  Future<void> _scanDevices() async {
    if (scanning) return;
    setState(() => scanning = true);
    final config = ref.read(transferConfigProvider);
    final caps = await ref.read(localCapabilitiesProvider.future);
    if (!mounted) return;
    await ref.read(lanDiscoveryProvider).scanOnce(
      localId: ref.read(transferDeviceIdProvider),
      localName: _localDeviceName(),
      transferPort: LanDiscovery.defaultTransferPort,
      mediums: config.enabledMediums,
      isReceiving: receiving,
      maxEstimatedMbps: caps.estimatedMaxMbps,
      hasUsb3: caps.hasUsb3,
      cpuCores: caps.cpuCores,
      duration: const Duration(seconds: 4),
    );
    if (mounted) {
      setState(() => scanning = false);
    }
  }

  Future<bool> _confirmIncomingFile(TransferManifest manifest) async {
    if (!mounted) return true;
    final caps = ref.read(localCapabilitiesProvider).valueOrNull;
    final senderMbps = manifest.estimatedMaxMbps;
    final localMbps = caps?.estimatedMaxMbps;
    double? effectiveMbps;
    if (senderMbps != null && localMbps != null) {
      effectiveMbps = senderMbps < localMbps ? senderMbps : localMbps;
    } else {
      effectiveMbps = senderMbps ?? localMbps;
    }
    final etaText = effectiveMbps != null && effectiveMbps > 0
        ? _formatEta(
            manifest.sizeBytes.toDouble(),
            effectiveMbps * 1024 * 1024,
          )
        : 'Calculating…';
    final pathsText = manifest.mediums.isNotEmpty
        ? manifest.mediums.join(' + ')
        : 'Wi-Fi LAN';
    final pin = _activeReceiveEngine?.pairingPin;

    final decision = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(AppIcons.download, size: 22),
            SizedBox(width: Space.xs),
            Expanded(child: Text('Incoming file')),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _InfoRow(
              label: 'From',
              value: manifest.senderName ?? 'Nearby Vaulty device',
            ),
            const SizedBox(height: Space.xs),
            _InfoRow(label: 'File', value: manifest.fileName),
            const SizedBox(height: Space.xs),
            _InfoRow(label: 'Size', value: bytesLabel(manifest.sizeBytes)),
            const SizedBox(height: Space.xs),
            _InfoRow(label: 'Paths', value: pathsText),
            const SizedBox(height: Space.xs),
            _InfoRow(label: 'Est. time', value: etaText),
            if (pin != null) ...[
              const SizedBox(height: Space.xs),
              _InfoRow(
                label: 'Security',
                value: 'AES-256-GCM · PIN $pin',
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Reject'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(AppIcons.check, size: 18),
            label: const Text('Accept'),
          ),
        ],
      ),
    );
    return decision ?? false;
  }

  Future<void> _sendFileTo(String host, int port) async {
    final picked = await FilePicker.platform.pickFiles();
    if (picked == null || picked.files.single.path == null) return;
    final file = File(picked.files.single.path!);
    final config = ref.read(transferConfigProvider);
    final caps = ref.read(localCapabilitiesProvider).valueOrNull;

    _lastTarget = (host, port);
    peakSpeedBps = 0;
    _lastElapsed = null;
    final sw = Stopwatch()..start();
    ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
      state: TransferState.preparing,
      fileName: picked.files.single.name,
    );

    final links = <TransferLink>[];
    var nextId = 1;
    try {
      // Connect Wi-Fi streams and USB tunnel concurrently (4x faster setup than sequential).
      final connectJobs = <Future<TransferLink?>>[];
      if (config.wifiEnabled) {
        final count = config.parallelStreamsPerLink.clamp(1, 8);
        for (var i = 0; i < count; i++) {
          final id = nextId++;
          connectJobs.add(
            TcpTransferLink.connect(
              id: id,
              medium: TransferMedium.wifi,
              host: host,
              port: port,
              timeout: const Duration(seconds: 3),
            ).then<TransferLink?>((l) => l, onError: (_) => null),
          );
        }
      }
      if (config.usbEnabled && host != UsbTransportHelper.adbTunnelHost) {
        final id = nextId++;
        connectJobs.add(
          TcpTransferLink.connect(
            id: id,
            medium: TransferMedium.usb,
            host: UsbTransportHelper.adbTunnelHost,
            port: UsbTransportHelper.adbTunnelPort,
            timeout: const Duration(milliseconds: 900),
          ).then<TransferLink?>((l) => l, onError: (_) => null),
        );
      }
      final results = await Future.wait(connectJobs);
      for (final l in results) {
        if (l != null) links.add(l);
      }
      if (links.isEmpty) {
        ref.read(transferSnapshotProvider.notifier).state =
            const TransferSnapshot(
              state: TransferState.failed,
              error:
                  'Could not connect over Wi-Fi or USB. Make sure the receiver is waiting.',
            );
        if (mounted) {
          notice(
            context,
            'Could not connect over Wi-Fi or USB. Make sure the receiver is waiting.',
          );
        }
        return;
      }

      final wifiOnly = links.every((l) => l.medium == TransferMedium.wifi);
      // Anti-bufferbloat Wi-Fi tuning: keep 2.4 GHz / congested APs responsive while
      // letting USB/Ethernet & fast multi-path use the full 16 MB window.
      final effectiveInFlightBytes = wifiOnly
          ? (Platform.isAndroid ? 4 * 1024 * 1024 : 8 * 1024 * 1024)
          : config.maxInFlightMb * 1024 * 1024;
      final overrideChunkBytes = (wifiOnly && Platform.isAndroid)
          ? 1024 * 1024
          : null;

      final sendEngine = MultiPathEngine(
        onSnapshot: (snap) {
          if (mounted) {
            if (snap.aggregateSpeedBps > peakSpeedBps) {
              peakSpeedBps = snap.aggregateSpeedBps;
            }
            ref.read(transferSnapshotProvider.notifier).state = snap;
          }
        },
      );
      _activeSendEngine = sendEngine;
      final result = await sendEngine.sendFile(
        file: file,
        links: links,
        enableEncryption: true,
        encryptChunks: !config.turboWireSpeed,
        autoCompress: config.autoCompress,
        maxInFlightBytes: effectiveInFlightBytes,
        overrideChunkSize: overrideChunkBytes,
        waitForApproval: true,
        senderName: _localDeviceName(),
        estimatedMaxMbps: caps?.estimatedMaxMbps,
      );
      sw.stop();
      if (mounted) {
        setState(() => _lastElapsed = sw.elapsed);
        notice(
          context,
          switch (result.state) {
            TransferState.completed =>
              'Sent ${result.fileName} in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s',
            TransferState.declined => 'Receiver rejected the file',
            TransferState.cancelled => 'Transfer cancelled',
            _ => result.error ?? 'Transfer ended',
          },
        );
      }
    } finally {
      _activeSendEngine = null;
      for (final l in links) {
        await l.close();
      }
    }
  }

  Future<void> _toggleReceive() async {
    final discovery = ref.read(lanDiscoveryProvider);
    if (receiving) {
      _activeReceiveEngine?.cancel();
      _activeReceiveEngine = null;
      _activePairingToken = null;
      await _receiverServer?.close();
      _receiverServer = null;
      discovery.stopReceivingBeacon();
      setState(() => receiving = false);
      return;
    }
    try {
      final server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        LanDiscovery.defaultTransferPort,
        shared: true,
      );
      final config = ref.read(transferConfigProvider);
      final caps = await ref.read(localCapabilitiesProvider.future);
      final primaryHost = caps.lanAddresses.isNotEmpty
          ? caps.lanAddresses.first
          : '127.0.0.1';
      _activePairingToken = PairingToken.create(
        host: primaryHost,
        port: LanDiscovery.defaultTransferPort,
        deviceName: _localDeviceName(),
      );
      _receiverServer = server;
      await discovery.startReceivingBeacon(
        localId: ref.read(transferDeviceIdProvider),
        localName: _localDeviceName(),
        transferPort: LanDiscovery.defaultTransferPort,
        mediums: config.enabledMediums,
        maxEstimatedMbps: caps.estimatedMaxMbps,
        hasUsb3: caps.hasUsb3,
        cpuCores: caps.cpuCores,
      );
      setState(() => receiving = true);
      if (mounted) {
        notice(context, 'Ready to receive — visible on LAN & pairing link');
      }

      final outDir = await _resolveOutputDir();
      var linkId = 1;
      server.listen((socket) {
        final medium = socket.address.address == '127.0.0.1'
            ? TransferMedium.usb
            : TransferMedium.wifi;
        final link = TcpTransferLink(
          id: linkId++,
          medium: medium,
          socket: socket,
        );

        if (_activeReceiveEngine != null) {
          _activeReceiveEngine!.attachReceiverLink(link);
          return;
        }

        peakSpeedBps = 0;
        _lastElapsed = null;
        final recvSw = Stopwatch()..start();
        final engine = MultiPathEngine(
          onSnapshot: (snap) {
            if (mounted) {
              if (snap.aggregateSpeedBps > peakSpeedBps) {
                peakSpeedBps = snap.aggregateSpeedBps;
              }
              ref.read(transferSnapshotProvider.notifier).state = snap;
            }
          },
        );
        _activeReceiveEngine = engine;
        engine
            .receiveFile(
              outputDir: outDir,
              links: [link],
              enableEncryption: true,
              onApprovalRequest: _confirmIncomingFile,
            )
            .then((result) {
              recvSw.stop();
              if (mounted) {
                setState(() => _lastElapsed = recvSw.elapsed);
                notice(
                  context,
                  switch (result.state) {
                    TransferState.completed =>
                      'Saved ${result.fileName} (${(recvSw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s)',
                    TransferState.declined => 'Rejected ${result.fileName}',
                    TransferState.cancelled => 'Transfer cancelled',
                    _ => result.error ?? 'Receive ended',
                  },
                );
              }
            })
            .whenComplete(() {
              if (identical(_activeReceiveEngine, engine)) {
                _activeReceiveEngine = null;
              }
            });
      });
    } catch (e) {
      if (mounted) {
        notice(context, 'Could not start receiver: $e');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(transferConfigProvider);
    final snap = ref.watch(transferSnapshotProvider);
    final peers = ref.watch(discoveredPeersProvider).valueOrNull ?? const [];
    final addrs = ref.watch(localAddressesProvider).valueOrNull;
    final caps = ref.watch(localCapabilitiesProvider).valueOrNull;

    final title = switch (_mode) {
      _ShareMode.landing => 'Direct Share',
      _ShareMode.receive => 'Receive files',
      _ShareMode.send => 'Send files',
    };
    final subtitle = switch (_mode) {
      _ShareMode.landing =>
        'Encrypted cross-platform sharing over Wi-Fi & USB.',
      _ShareMode.receive =>
        'Share your pairing link or stay visible on local Wi-Fi.',
      _ShareMode.send => 'Pair with a link or pick a nearby ready receiver.',
    };

    return AppPage(
      title: title,
      subtitle: subtitle,
      actions: [
        if (_mode != _ShareMode.landing)
          AppIconButton(
            label: 'Back to Receive / Send',
            icon: AppIcons.back,
            onPressed: _backToLanding,
          ),
        if (_mode == _ShareMode.send)
          AppIconButton(
            label: scanning ? 'Scanning…' : 'Refresh devices',
            icon: AppIcons.refresh,
            onPressed: scanning
                ? null
                : () {
                    _scanDevices();
                    ref.invalidate(localAddressesProvider);
                  },
          )
        else
          AppIconButton(
            label: 'Refresh hardware capabilities',
            icon: AppIcons.refresh,
            onPressed: () async {
              await CapabilityCache.clear();
              ref.invalidate(localCapabilitiesProvider);
              ref.invalidate(localAddressesProvider);
            },
          ),
      ],
      children: [
        if (_mode == _ShareMode.landing) ...[
          // Primary two-option choice: Receive & Send
          AppCard(
            onTap: _enterReceiveMode,
            padding: const EdgeInsets.all(Space.lg),
            child: Row(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: context.tokens.mint.withValues(alpha: 0.25),
                    borderRadius: Corners.thumb,
                  ),
                  child: Icon(
                    AppIcons.download,
                    color: context.colors.onSurface,
                    size: 26,
                  ),
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Receive',
                        style: context.type.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        receiving
                            ? 'Active · Waiting on port ${LanDiscovery.defaultTransferPort}'
                            : 'Open receiver, create pairing link & accept files securely',
                        style: context.mutedCaption,
                      ),
                    ],
                  ),
                ),
                const Icon(AppIcons.forward, size: 20),
              ],
            ),
          ),
          AppCard(
            onTap: _enterSendMode,
            padding: const EdgeInsets.all(Space.lg),
            child: Row(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: context.colors.primaryContainer,
                    borderRadius: Corners.thumb,
                  ),
                  child: Icon(
                    AppIcons.share,
                    color: context.colors.onPrimaryContainer,
                    size: 26,
                  ),
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Send',
                        style: context.type.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Paste a pairing link or scan nearby devices to share',
                        style: context.mutedCaption,
                      ),
                    ],
                  ),
                ),
                const Icon(AppIcons.forward, size: 20),
              ],
            ),
          ),
          if (caps != null) _buildCapabilitiesCard(context, caps),
          if (snap.state != TransferState.idle) _buildProgressCard(context, snap),
        ] else if (_mode == _ShareMode.receive) ...[
          // Receive Mode
          AppCard(
            padding: const EdgeInsets.all(Space.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: receiving
                            ? context.tokens.mint.withValues(alpha: 0.25)
                            : context.colors.surfaceContainer,
                        borderRadius: Corners.thumb,
                      ),
                      child: Icon(
                        receiving ? AppIcons.check : AppIcons.download,
                        color: context.colors.onSurface,
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            receiving
                                ? 'Ready to receive files'
                                : 'Receiver stopped',
                            style: context.type.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            receiving
                                ? 'Listening on port ${LanDiscovery.defaultTransferPort} · AES-256-GCM'
                                : 'Tap Start receiving to accept encrypted transfers',
                            style: context.mutedCaption,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                SizedBox(
                  height: Metrics.touch,
                  child: AppButton(
                    label: receiving ? 'Stop receiving' : 'Start receiving',
                    icon: receiving ? AppIcons.close : AppIcons.download,
                    secondary: receiving,
                    onPressed: _toggleReceive,
                  ),
                ),
              ],
            ),
          ),
          if (receiving && _activePairingToken != null)
            AppCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SectionHeader(
                    'Secure pairing link',
                    subtitle:
                        'Share this temporary link (expires in 3 min). Private hotspot requires OS approval.',
                  ),
                  Container(
                    padding: const EdgeInsets.all(Space.sm),
                    decoration: BoxDecoration(
                      color: context.colors.surfaceContainer,
                      borderRadius: Corners.thumb,
                    ),
                    child: Text(
                      _activePairingToken!.toUriString(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: context.type.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                  const SizedBox(height: Space.sm),
                  AppButton(
                    label: 'Copy pairing link',
                    icon: AppIcons.share,
                    secondary: true,
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: _activePairingToken!.toUriString()),
                      );
                      notice(context, 'Pairing link copied (valid for 3 minutes)');
                    },
                  ),
                  const SizedBox(height: Space.xs),
                  Text(
                    'Session: ${_activePairingToken!.sessionId.substring(0, 12)}… · Host: ${_activePairingToken!.host}:${_activePairingToken!.port}',
                    style: context.mutedCaption,
                  ),
                ],
              ),
            ),
          if (snap.state != TransferState.idle) _buildProgressCard(context, snap),
          if (caps != null) _buildCapabilitiesCard(context, caps),
        ] else ...[
          // Send Mode
          if (snap.state != TransferState.idle) _buildProgressCard(context, snap),

          // Option 1: Nearby Devices (on-demand 4s scan)
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SectionHeader(
                        'Nearby devices',
                        subtitle: scanning
                            ? 'Scanning Wi-Fi for 4 seconds…'
                            : peers.isEmpty
                            ? 'Tap Refresh to scan nearby receivers'
                            : '${peers.length} found · receivers shown first',
                      ),
                    ),
                    TextButton.icon(
                      onPressed: scanning ? null : _scanDevices,
                      icon: scanning
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(AppIcons.refresh, size: 18),
                      label: Text(scanning ? 'Scanning' : 'Refresh'),
                    ),
                  ],
                ),
                if (scanning && peers.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: Space.sm),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Text(
                            'Looking for devices waiting to receive…',
                            style: context.mutedCaption,
                          ),
                        ),
                      ],
                    ),
                  )
                else if (peers.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: Space.sm),
                    child: Text(
                      'No devices found yet. Open Direct Share → Receive on the other device, then press Refresh.',
                      style: context.mutedCaption,
                    ),
                  )
                else
                  for (final p in peers) ...[
                    Material(
                      color: p.isReceiving
                          ? context.tokens.mint.withValues(alpha: 0.12)
                          : context.colors.surfaceContainer,
                      borderRadius: Corners.card,
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () => _sendFileTo(p.host, p.port),
                        child: Padding(
                          padding: const EdgeInsets.all(Space.sm + 2),
                          child: Row(
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                decoration: BoxDecoration(
                                  color: p.isReceiving
                                      ? context.tokens.mint
                                            .withValues(alpha: 0.25)
                                      : context.colors.surface,
                                  borderRadius: Corners.thumb,
                                ),
                                child: Icon(
                                  p.isReceiving
                                      ? AppIcons.download
                                      : AppIcons.share,
                                  color: context.colors.onSurface,
                                ),
                              ),
                              const SizedBox(width: Space.sm),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      p.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: context.type.bodyLarge?.copyWith(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      p.isReceiving
                                          ? 'Ready to receive · ${p.host}'
                                          : '${p.host}:${p.port}',
                                      style: context.mutedCaption,
                                    ),
                                    if (p.maxEstimatedMbps != null) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        'Est: ~${(caps != null ? (p.maxEstimatedMbps! < caps.estimatedMaxMbps ? p.maxEstimatedMbps! : caps.estimatedMaxMbps) : p.maxEstimatedMbps!).round()} MB/s${p.hasUsb3 ? ' · USB 3.0' : ''}${p.cpuCores != null ? ' · ${p.cpuCores} cores' : ''}',
                                        style: context.type.labelSmall?.copyWith(
                                          color: context.colors.primary,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: Space.xs),
                              FilledButton(
                                onPressed: () => _sendFileTo(p.host, p.port),
                                child: const Text('Send'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                  ],
              ],
            ),
          ),

          // Option 2: Pairing Link / Manual IP / USB Tunnel
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SectionHeader(
                  'Pair by link or IP / USB',
                  subtitle: 'Use when Wi-Fi blocks broadcast discovery',
                ),
                AppTextField(
                  label: 'Pairing link (vaulty://ds1?...)',
                  hint: 'Paste link copied from receiver',
                  controller: pairCtrl,
                ),
                const SizedBox(height: Space.sm),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      flex: 2,
                      child: AppTextField(
                        label: 'Host IP',
                        hint: '192.168.1.x or 127.0.0.1',
                        controller: hostCtrl,
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    SizedBox(
                      width: 108,
                      child: AppTextField(
                        label: 'Port',
                        hint: '45789',
                        controller: portCtrl,
                        keyboardType: TextInputType.number,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: Space.md),
                SizedBox(
                  height: Metrics.touch,
                  child: AppButton(
                    label: 'Select file & send',
                    icon: AppIcons.share,
                    onPressed: () {
                      final rawPair = pairCtrl.text.trim();
                      if (rawPair.isNotEmpty) {
                        final token = PairingToken.tryParse(rawPair);
                        if (token == null) {
                          notice(context, 'Invalid pairing link.');
                          return;
                        }
                        if (token.isExpired) {
                          notice(
                            context,
                            'Pairing link expired. Generate a fresh link on the receiver.',
                          );
                          return;
                        }
                        _sendFileTo(token.host, token.port);
                        return;
                      }
                      final host = hostCtrl.text.trim();
                      final port =
                          int.tryParse(portCtrl.text.trim()) ??
                          LanDiscovery.defaultTransferPort;
                      if (host.isEmpty) {
                        notice(
                          context,
                          'Enter a target IP address or paste a pairing link.',
                        );
                        return;
                      }
                      _sendFileTo(host, port);
                    },
                  ),
                ),
              ],
            ),
          ),

          // Active Mediums
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SectionHeader(
                  'Active mediums',
                  subtitle: 'Combine independent links for higher throughput',
                ),
                Wrap(
                  spacing: Space.xs,
                  runSpacing: Space.xs,
                  children: [
                    AppChip(
                      label: 'Wi-Fi LAN',
                      selected: config.wifiEnabled,
                      onTap: () => ref
                          .read(transferConfigProvider.notifier)
                          .state = config.copyWith(
                        wifiEnabled: !config.wifiEnabled,
                      ),
                    ),
                    AppChip(
                      label: 'USB',
                      selected: config.usbEnabled,
                      onTap: () => ref
                          .read(transferConfigProvider.notifier)
                          .state = config.copyWith(
                        usbEnabled: !config.usbEnabled,
                      ),
                    ),
                    AppChip(
                      label: config.turboWireSpeed
                          ? 'Turbo (Wire Speed)'
                          : 'Full E2EE (Slower)',
                      selected: config.turboWireSpeed,
                      onTap: () => ref
                          .read(transferConfigProvider.notifier)
                          .state = config.copyWith(
                        turboWireSpeed: !config.turboWireSpeed,
                      ),
                    ),
                    AppChip(
                      label: 'Auto-compress',
                      selected: config.autoCompress,
                      onTap: () => ref
                          .read(transferConfigProvider.notifier)
                          .state = config.copyWith(
                        autoCompress: !config.autoCompress,
                      ),
                    ),
                  ],
                ),
                if (addrs != null) ...[
                  const SizedBox(height: Space.sm),
                  Text(
                    'This device · LAN: ${(addrs['lan'] ?? []).join(', ').ifEmpty('none')} · USB: ${(addrs['usb'] ?? []).join(', ').ifEmpty('adb reverse')}',
                    style: context.mutedCaption,
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCapabilitiesCard(BuildContext context, DeviceCapabilities caps) =>
      AppCard(
        padding: const EdgeInsets.all(Space.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(AppIcons.check, color: context.tokens.mint, size: 20),
                const SizedBox(width: Space.xs),
                Expanded(
                  child: Text(
                    'Est. local speed: ~${caps.estimatedMaxMbps.round()} MB/s',
                    style: context.type.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                StatusPill(
                  caps.hasUsb3 ? 'USB 3.0' : 'USB 2.0',
                  tone: caps.hasUsb3
                      ? StatusTone.healthy
                      : StatusTone.neutral,
                ),
              ],
            ),
            const SizedBox(height: Space.xs),
            Wrap(
              spacing: Space.xs,
              runSpacing: Space.xxs,
              children: [
                StatusPill('${caps.cpuCores} cores'),
                StatusPill('${caps.recommendedStreams} streams'),
                StatusPill(
                  '${caps.recommendedChunkBytes ~/ (1024 * 1024)} MB chunks',
                ),
                const StatusPill('AES-256-GCM', tone: StatusTone.healthy),
                if (caps.lanAddresses.isNotEmpty)
                  const StatusPill('Wi-Fi LAN', tone: StatusTone.healthy)
                else
                  const StatusPill('Wi-Fi unavailable'),
              ],
            ),
          ],
        ),
      );

  Widget _buildProgressCard(BuildContext context, TransferSnapshot snap) {
    final isIndeterminate =
        snap.state == TransferState.scanning ||
        snap.state == TransferState.preparing ||
        snap.state == TransferState.waitingApproval ||
        snap.state == TransferState.reconstructing ||
        snap.state == TransferState.verifying;
    final remainingChunks =
        (snap.totalChunks - snap.completedChunks).clamp(0, snap.totalChunks);

    return RepaintBoundary(
      child: AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    snap.fileName ?? 'Transfer',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.type.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                StatusPill(
                  _stateLabel(snap.state),
                  tone: _stateTone(snap.state),
                ),
              ],
            ),
            const SizedBox(height: Space.sm),
            if (isIndeterminate)
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: const LinearProgressIndicator(minHeight: 8),
              )
            else
              StatBar(value: snap.progress, label: 'Transfer progress'),
            const SizedBox(height: Space.sm),
            if (snap.totalBytes > 0)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${bytesLabel(snap.transferredBytes)} / ${bytesLabel(snap.totalBytes)} · $remainingChunks left',
                      style: context.mutedCaption,
                    ),
                  ),
                  Text(
                    '${(snap.progress * 100).toStringAsFixed(0)}%',
                    style: context.type.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            if (snap.state == TransferState.transferring &&
                snap.aggregateSpeedBps > 0) ...[
              const SizedBox(height: Space.xs),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${bytesLabel(snap.aggregateSpeedBps.round())}/s${peakSpeedBps > 0 ? ' (peak ${bytesLabel(peakSpeedBps.round())}/s)' : ''}',
                      style: context.type.labelLarge?.copyWith(
                        color: context.colors.primary,
                      ),
                    ),
                  ),
                  Text(
                    'ETA ${_formatEta((snap.totalBytes - snap.transferredBytes).toDouble(), snap.aggregateSpeedBps)}',
                    style: context.mutedCaption,
                  ),
                ],
              ),
            ],
            if (snap.state == TransferState.completed && _lastElapsed != null) ...[
              const SizedBox(height: Space.xs),
              Text(
                'Total time: ${(_lastElapsed!.inMilliseconds / 1000).toStringAsFixed(2)}s',
                style: context.type.labelLarge?.copyWith(
                  color: context.colors.primary,
                ),
              ),
            ],
            if (snap.outputPath != null &&
                snap.state == TransferState.completed) ...[
              const SizedBox(height: Space.xs),
              Text(
                'Saved to: ${snap.outputPath}',
                style: context.mutedCaption,
              ),
            ],
            if (snap.pairingPin != null) ...[
              const SizedBox(height: Space.xs),
              Text(
                'Encrypted (AES-256-GCM) · Verify PIN ${snap.pairingPin}',
                style: context.type.labelSmall?.copyWith(
                  color: context.colors.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            if (snap.error != null) ...[
              const SizedBox(height: Space.xs),
              Text(snap.error!, style: context.dangerLabel),
            ],
            if (snap.state == TransferState.preparing ||
                snap.state == TransferState.waitingApproval ||
                snap.state == TransferState.transferring ||
                snap.state == TransferState.paused) ...[
              const SizedBox(height: Space.sm),
              Row(
                children: [
                  if (snap.state == TransferState.transferring ||
                      snap.state == TransferState.paused) ...[
                    Expanded(
                      child: AppButton(
                        label: snap.state == TransferState.paused
                            ? 'Resume'
                            : 'Pause',
                        icon: snap.state == TransferState.paused
                            ? AppIcons.check
                            : AppIcons.close,
                        secondary: true,
                        onPressed: () {
                          if (snap.state == TransferState.paused) {
                            _activeSendEngine?.resume();
                            _activeReceiveEngine?.resume();
                          } else {
                            _activeSendEngine?.pause();
                            _activeReceiveEngine?.pause();
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: Space.xs),
                  ],
                  Expanded(
                    child: AppButton(
                      label: 'Cancel',
                      icon: AppIcons.close,
                      danger: true,
                      onPressed: () {
                        _activeSendEngine?.cancel();
                        _activeReceiveEngine?.cancel();
                      },
                    ),
                  ),
                ],
              ),
            ] else if ((snap.state == TransferState.failed ||
                    snap.state == TransferState.cancelled ||
                    snap.state == TransferState.declined) &&
                _lastTarget != null &&
                _mode == _ShareMode.send) ...[
              const SizedBox(height: Space.sm),
              AppButton(
                label: 'Restart transfer',
                icon: AppIcons.refresh,
                secondary: true,
                onPressed: () => _sendFileTo(_lastTarget!.$1, _lastTarget!.$2),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SizedBox(
        width: 72,
        child: Text(
          label,
          style: context.mutedCaption?.copyWith(fontWeight: FontWeight.w600),
        ),
      ),
      Expanded(
        child: Text(
          value,
          style: context.type.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
        ),
      ),
    ],
  );
}

extension _IfEmpty on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
