import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/app_widgets.dart';
import '../data/lan_discovery.dart';
import '../data/usb_transport.dart';
import '../domain/pairing_token.dart';
import '../domain/transfer_models.dart';
import '../engine/multipath_engine.dart';
import '../engine/transfer_transport.dart';
import '../providers/transfer_providers.dart';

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
  MultiPathEngine? _activeSendEngine;
  MultiPathEngine? _activeReceiveEngine;
  ServerSocket? _receiverServer;
  PairingToken? _activePairingToken;
  bool receiving = false;
  bool scanning = false;
  double peakSpeedBps = 0;
  String? _resolvedDeviceName;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadDeviceName();
      if (mounted) _scanDevices();
    });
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
    TransferState.preparing => 'Chunking file…',
    TransferState.waitingApproval => 'Waiting for receiver approval…',
    TransferState.transferring => 'Transferring chunks…',
    TransferState.reconstructing => 'Reconstructing file…',
    TransferState.verifying => 'Verifying checksum…',
    TransferState.paused => 'Paused',
    TransferState.completed => 'Completed',
    TransferState.declined => 'Declined by receiver',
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
            _ApprovalRow(
              label: 'From',
              value: manifest.senderName ?? 'Nearby Vaulty device',
            ),
            const SizedBox(height: Space.xs),
            _ApprovalRow(label: 'File', value: manifest.fileName),
            const SizedBox(height: Space.xs),
            _ApprovalRow(label: 'Size', value: bytesLabel(manifest.sizeBytes)),
            const SizedBox(height: Space.xs),
            _ApprovalRow(label: 'Paths', value: pathsText),
            const SizedBox(height: Space.xs),
            _ApprovalRow(label: 'Est. time', value: etaText),
            if (pin != null) ...[
              const SizedBox(height: Space.xs),
              _ApprovalRow(
                label: 'Security',
                value: 'AES-256-GCM · PIN $pin',
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Decline'),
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

    peakSpeedBps = 0;
    ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
      state: TransferState.preparing,
      fileName: picked.files.single.name,
    );

    final links = <TransferLink>[];
    var nextId = 1;
    try {
      if (config.wifiEnabled) {
        for (var i = 0; i < config.parallelStreamsPerLink.clamp(1, 8); i++) {
          try {
            links.add(
              await TcpTransferLink.connect(
                id: nextId++,
                medium: TransferMedium.wifi,
                host: host,
                port: port,
              ),
            );
          } catch (_) {}
        }
      }
      if (config.usbEnabled && host != UsbTransportHelper.adbTunnelHost) {
        try {
          links.add(
            await TcpTransferLink.connect(
              id: nextId++,
              medium: TransferMedium.usb,
              host: UsbTransportHelper.adbTunnelHost,
              port: UsbTransportHelper.adbTunnelPort,
              timeout: const Duration(milliseconds: 900),
            ),
          );
        } catch (_) {}
      }
      if (links.isEmpty) {
        ref.read(transferSnapshotProvider.notifier).state =
            const TransferSnapshot(
              state: TransferState.failed,
              error: 'Could not connect over Wi-Fi or USB.',
            );
        if (mounted) {
          notice(
            context,
            'Could not connect over Wi-Fi or USB. Make sure the receiver is waiting.',
          );
        }
        return;
      }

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
        maxInFlightBytes: config.maxInFlightMb * 1024 * 1024,
        waitForApproval: true,
        senderName: _localDeviceName(),
        estimatedMaxMbps: caps?.estimatedMaxMbps,
      );
      if (mounted) {
        notice(
          context,
          switch (result.state) {
            TransferState.completed =>
              'Sent ${result.fileName} over ${links.length} stream(s)',
            TransferState.declined => 'Receiver declined the file',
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
        notice(
          context,
          'Ready to receive — visible to nearby Vaulty devices',
        );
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

        // If a receive session is already active, attach sockets #2..N directly!
        if (_activeReceiveEngine != null) {
          _activeReceiveEngine!.attachReceiverLink(link);
          return;
        }

        peakSpeedBps = 0;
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
              if (mounted) {
                notice(
                  context,
                  switch (result.state) {
                    TransferState.completed =>
                      'Saved ${result.fileName} to ${result.outputPath}',
                    TransferState.declined => 'Declined ${result.fileName}',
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

    final isIndeterminate =
        snap.state == TransferState.scanning ||
        snap.state == TransferState.preparing ||
        snap.state == TransferState.waitingApproval ||
        snap.state == TransferState.reconstructing ||
        snap.state == TransferState.verifying;

    return AppPage(
      title: 'Direct Share',
      subtitle: 'Bond Wi-Fi & USB for maximum local speed.',
      actions: [
        AppIconButton(
          label: scanning ? 'Scanning…' : 'Scan nearby devices',
          icon: AppIcons.refresh,
          onPressed: scanning
              ? null
              : () {
                  _scanDevices();
                  ref.invalidate(localAddressesProvider);
                },
        ),
      ],
      children: [
        // 0. Auto-Detected Hardware Speed & Max Capability Card
        if (caps != null)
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
                        'Your max speed: ~${caps.estimatedMaxMbps.round()} MB/s',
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
                Text(
                  caps.recommendedMethod,
                  style: context.type.bodyMedium?.copyWith(
                    color: context.colors.primary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: Space.xs),
                Wrap(
                  spacing: Space.xs,
                  runSpacing: Space.xxs,
                  children: [
                    StatusPill('${caps.cpuCores} CPU cores'),
                    StatusPill('${caps.recommendedStreams} streams'),
                    StatusPill(
                      '${caps.recommendedChunkBytes ~/ (1024 * 1024)} MB chunks',
                    ),
                    if (caps.hasWifi6OrEthernet)
                      const StatusPill('Ethernet', tone: StatusTone.healthy)
                    else if (caps.lanAddresses.isNotEmpty)
                      const StatusPill('Wi-Fi LAN', tone: StatusTone.healthy),
                  ],
                ),
              ],
            ),
          ),

        // 1. Primary Receive Card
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
                      color: receiving
                          ? context.tokens.mint
                          : context.colors.onSurface,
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
                              : 'Receive on this device',
                          style: context.type.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          receiving
                              ? 'Broadcasting on port ${LanDiscovery.defaultTransferPort}'
                              : 'Turn on so nearby devices discover you',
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
              if (receiving && _activePairingToken != null) ...[
                const SizedBox(height: Space.sm),
                AppButton(
                  label: 'Copy secure pairing link',
                  icon: AppIcons.share,
                  secondary: true,
                  onPressed: () {
                    final uri = _activePairingToken!.toUriString();
                    Clipboard.setData(ClipboardData(text: uri));
                    notice(context, 'Pairing link copied (valid for 3 minutes)');
                  },
                ),
              ],
            ],
          ),
        ),

        // 2. Live Sequential Progress Card
        if (snap.state != TransferState.idle)
          RepaintBoundary(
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
                            '${bytesLabel(snap.transferredBytes)} / ${bytesLabel(snap.totalBytes)} · ${snap.completedChunks}/${snap.totalChunks} chunks',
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
                  if (snap.outputPath != null &&
                      snap.state == TransferState.completed) ...[
                    const SizedBox(height: Space.xs),
                    Text(
                      'Saved to: ${snap.outputPath}',
                      style: context.mutedCaption,
                    ),
                  ],
                  if (snap.hedgedChunks > 0 || snap.retriedChunks > 0) ...[
                    const SizedBox(height: Space.xs),
                    Text(
                      'Raced: ${snap.hedgedChunks} · Retried: ${snap.retriedChunks}',
                      style: context.mutedCaption,
                    ),
                  ],
                  if (snap.pairingPin != null) ...[
                    const SizedBox(height: Space.xs),
                    Text(
                      'Encrypted (AES-256-GCM) · Verify PIN ${snap.pairingPin}',
                      style: context.type.labelSmall?.copyWith(
                        color: context.tokens.mint,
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
                  ],
                ],
              ),
            ),
          ),

        // 3. On-Demand Nearby Devices Card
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
                    'No devices found yet. Open Direct Share and tap Start receiving on the other device, then press Refresh.',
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
                                    ? context.tokens.mint.withValues(alpha: 0.25)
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
                                      'Max: ~${(caps != null ? (p.maxEstimatedMbps! < caps.estimatedMaxMbps ? p.maxEstimatedMbps! : caps.estimatedMaxMbps) : p.maxEstimatedMbps!).round()} MB/s${p.hasUsb3 ? ' · USB 3.0' : ''}${p.cpuCores != null ? ' · ${p.cpuCores} cores' : ''}',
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

        // 4. Medium Toggles
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionHeader(
                'Active mediums',
                subtitle: 'Combine links for higher throughput',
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
                    label: 'Internet (soon)',
                    selected: config.internetEnabled,
                    onTap: () => notice(
                      context,
                      'Internet relay / WebRTC bonding arrives in Phase 3.',
                    ),
                  ),
                  AppChip(
                    label: 'Bluetooth (fallback)',
                    selected: config.bluetoothEnabled,
                    onTap: () => notice(
                      context,
                      'Bluetooth is reserved for discovery & fallback (~0.2–2 MB/s).',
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

        // 5. Manual IP / USB Tunnel Fallback
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SectionHeader(
                'Connect by IP / USB tunnel',
                subtitle: 'Use when Wi-Fi blocks auto-discovery',
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    flex: 3,
                    child: AppTextField(
                      label: 'Host IP',
                      hint: '192.168.1.x or 127.0.0.1',
                      controller: hostCtrl,
                    ),
                  ),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: AppTextField(
                      label: 'Port',
                      hint: '45789',
                      controller: portCtrl,
                      keyboardType: TextInputType.number,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Space.sm),
              AppTextField(
                label: 'Or paste pairing link (vaulty://ds1?...)',
                hint: 'vaulty://ds1?v=1&sid=...',
                controller: pairCtrl,
              ),
              const SizedBox(height: Space.md),
              SizedBox(
                height: Metrics.touch,
                child: AppButton(
                  label: 'Send file',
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
      ],
    );
  }
}

class _ApprovalRow extends StatelessWidget {
  const _ApprovalRow({required this.label, required this.value});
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
