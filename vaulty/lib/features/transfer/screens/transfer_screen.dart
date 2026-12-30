import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/app_widgets.dart';
import '../data/lan_discovery.dart';
import '../data/usb_transport.dart';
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
  MultiPathEngine? _activeEngine;
  ServerSocket? _receiverServer;
  bool receiving = false;
  double peakSpeedBps = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _startDiscovery());
  }

  @override
  void dispose() {
    _activeEngine?.cancel();
    _receiverServer?.close();
    hostCtrl.dispose();
    portCtrl.dispose();
    super.dispose();
  }

  void _startDiscovery() async {
    final config = ref.read(transferConfigProvider);
    final caps = await ref.read(localCapabilitiesProvider.future);
    if (!mounted) return;
    ref.read(lanDiscoveryProvider).start(
      localId: ref.read(transferDeviceIdProvider),
      localName: Platform.localHostname.isNotEmpty
          ? Platform.localHostname
          : 'Vaulty Device',
      transferPort: LanDiscovery.defaultTransferPort,
      mediums: config.enabledMediums,
      isReceiving: receiving,
      maxEstimatedMbps: caps.estimatedMaxMbps,
      hasUsb3: caps.hasUsb3,
      cpuCores: caps.cpuCores,
    );
  }

  Future<void> _sendFileTo(String host, int port) async {
    final picked = await FilePicker.platform.pickFiles();
    if (picked == null || picked.files.single.path == null) return;
    final file = File(picked.files.single.path!);
    final config = ref.read(transferConfigProvider);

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
        if (mounted) {
          notice(
            context,
            'Could not connect over Wi-Fi or USB. Make sure the receiver is waiting.',
          );
        }
        return;
      }

      _activeEngine = MultiPathEngine(
        onSnapshot: (snap) {
          if (mounted) {
            if (snap.aggregateSpeedBps > peakSpeedBps) {
              peakSpeedBps = snap.aggregateSpeedBps;
            }
            ref.read(transferSnapshotProvider.notifier).state = snap;
          }
        },
      );
      final result = await _activeEngine!.sendFile(
        file: file,
        links: links,
        maxInFlightBytes: config.maxInFlightMb * 1024 * 1024,
      );
      if (mounted) {
        notice(
          context,
          result.state == TransferState.completed
              ? 'Sent ${result.fileName} over ${links.length} link(s)'
              : (result.error ?? 'Transfer ended'),
        );
      }
    } finally {
      for (final l in links) {
        await l.close();
      }
    }
  }

  Future<void> _toggleReceive() async {
    final discovery = ref.read(lanDiscoveryProvider);
    if (receiving) {
      _activeEngine?.cancel();
      await _receiverServer?.close();
      _receiverServer = null;
      discovery.setReceiving(false);
      setState(() => receiving = false);
      return;
    }
    try {
      final server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        LanDiscovery.defaultTransferPort,
        shared: true,
      );
      _receiverServer = server;
      discovery.setReceiving(true);
      setState(() => receiving = true);
      if (mounted) {
        notice(
          context,
          'Ready to receive — visible to nearby Vaulty devices',
        );
      }
      final links = <TransferLink>[];
      var linkId = 1;
      server.listen((socket) {
        final medium = socket.address.address == '127.0.0.1'
            ? TransferMedium.usb
            : TransferMedium.wifi;
        links.add(
          TcpTransferLink(id: linkId++, medium: medium, socket: socket),
        );
        if (links.length == 1) {
          final outDir = Directory(
            '${Directory.systemTemp.path}${Platform.pathSeparator}vaulty-received',
          );
          _activeEngine = MultiPathEngine(
            onSnapshot: (snap) {
              if (mounted) {
                ref.read(transferSnapshotProvider.notifier).state = snap;
              }
            },
          );
          _activeEngine!.receiveFile(outputDir: outDir, links: links);
        }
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

    return AppPage(
      title: 'Direct Share',
      subtitle: 'Bond Wi-Fi & USB for maximum local speed.',
      actions: [
        AppIconButton(
          label: 'Refresh devices',
          icon: AppIcons.refresh,
          onPressed: () {
            _startDiscovery();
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

        // 1. Primary Receive Card (big, unmistakable click target)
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
            ],
          ),
        ),

        // 2. Live Progress Card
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
                        snap.state.name.toUpperCase(),
                        tone: snap.state == TransferState.completed
                            ? StatusTone.healthy
                            : snap.state == TransferState.failed
                            ? StatusTone.danger
                            : StatusTone.neutral,
                      ),
                    ],
                  ),
                  const SizedBox(height: Space.sm),
                  StatBar(value: snap.progress, label: 'Transfer progress'),
                  const SizedBox(height: Space.sm),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${bytesLabel(snap.transferredBytes)} / ${bytesLabel(snap.totalBytes)} · ${snap.completedChunks}/${snap.totalChunks} chunks',
                          style: context.mutedCaption,
                        ),
                      ),
                      Text(
                        '${bytesLabel(snap.aggregateSpeedBps.round())}/s${peakSpeedBps > 0 ? ' (peak ${bytesLabel(peakSpeedBps.round())}/s)' : ''}',
                        style: context.type.labelLarge?.copyWith(
                          color: context.colors.primary,
                        ),
                      ),
                    ],
                  ),
                  if (snap.hedgedChunks > 0 || snap.retriedChunks > 0) ...[
                    const SizedBox(height: Space.xs),
                    Text(
                      'Raced: ${snap.hedgedChunks} · Retried: ${snap.retriedChunks}',
                      style: context.mutedCaption,
                    ),
                  ],
                  if (snap.error != null) ...[
                    const SizedBox(height: Space.xs),
                    Text(snap.error!, style: context.dangerLabel),
                  ],
                ],
              ),
            ),
          ),

        // 3. Auto-Discovered Nearby Devices (ready receivers highlighted first)
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SectionHeader(
                'Nearby devices',
                subtitle: peers.isEmpty
                    ? 'Scanning Wi-Fi automatically…'
                    : '${peers.length} found · receivers shown first',
              ),
              if (peers.isEmpty)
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
                          'Open Direct Share and tap Start receiving on the other device.',
                          style: context.mutedCaption,
                        ),
                      ),
                    ],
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
              const SizedBox(height: Space.md),
              SizedBox(
                height: Metrics.touch,
                child: AppButton(
                  label: 'Send file',
                  icon: AppIcons.share,
                  onPressed: () {
                    final host = hostCtrl.text.trim();
                    final port =
                        int.tryParse(portCtrl.text.trim()) ??
                        LanDiscovery.defaultTransferPort;
                    if (host.isEmpty) {
                      notice(context, 'Enter a target IP address first.');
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

extension _IfEmpty on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
