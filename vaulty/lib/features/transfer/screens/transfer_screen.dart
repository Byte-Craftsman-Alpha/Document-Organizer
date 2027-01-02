import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/app_widgets.dart';
import '../data/capability_cache.dart';
import '../data/lan_discovery.dart';
import '../data/local_ap_bridge.dart';
import '../data/transfer_history.dart';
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

class _TransferScreenState extends ConsumerState<TransferScreen>
    with WidgetsBindingObserver {
  final hostCtrl = TextEditingController();
  final portCtrl = TextEditingController(
    text: '${LanDiscovery.defaultTransferPort}',
  );

  _ShareMode _mode = _ShareMode.landing;
  int _sendTab = 0; // 0 = Nearby, 1 = Scan QR (lazy camera), 2 = Manual
  MobileScannerController? _scannerCtrl;
  bool _qrHandling = false;
  Duration? _lastElapsed;

  MultiPathEngine? _activeSendEngine;
  MultiPathEngine? _activeReceiveEngine;
  ServerSocket? _receiverServer;
  PairingToken? _activePairingToken;
  LocalApInfo? _apInfo;
  bool _apStarting = false;
  bool _qrMorphing = false;
  String _qrOverlayReason = 'Creating sharing point…';
  bool _allowLanFallback = false;
  bool _pickingFile = false;
  String? _pickStatus;
  double? _pickProgress;
  bool _apSuspendedInBackground = false;
  bool _appInBackground = false;
  bool _stopAfterActiveTransfer = false;
  String? _apConnectedLabel;
  int _lastNotifMs = 0;
  TransferState? _lastNotifState;
  bool receiving = false;
  bool scanning = false;
  double peakSpeedBps = 0;
  String? _resolvedDeviceName;
  (String host, int port)? _lastTarget;
  PairingToken? _lastPairingToken;
  (File file, String name, int size)? _lastPickedFile;
  List<TransferHistoryEntry> _history = const [];

  bool get _apReady =>
      !_qrMorphing &&
      (!Platform.isAndroid ||
          _allowLanFallback ||
          (_apInfo?.active == true && !_apStarting));

  bool get _apFailed =>
      Platform.isAndroid &&
      !_apStarting &&
      !_qrMorphing &&
      !_allowLanFallback &&
      _apInfo != null &&
      !_apInfo!.active;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    LocalApBridge.setOnApLost(() {
      if (!mounted) return;
      final hadAp = _apConnectedLabel != null;
      setState(() => _apConnectedLabel = null);
      if (hadAp && _mode == _ShareMode.send) {
        notice(context, 'Receiver Wi-Fi link dropped — will reconnect on send/retry.');
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadDeviceName();
      _loadHistory();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _appInBackground = true;
      // Turn off Temporary AP when idle and user leaves the app.
      if (!_isTransferActive &&
          _activeReceiveEngine == null &&
          _activeSendEngine == null &&
          !_apStarting &&
          _apInfo?.active == true) {
        _apSuspendedInBackground = true;
        _apInfo = null;
        LocalApBridge.stopTemporaryAp();
      }
    } else if (state == AppLifecycleState.resumed) {
      _appInBackground = false;
      if (_apSuspendedInBackground &&
          _mode == _ShareMode.receive &&
          receiving &&
          !_stopAfterActiveTransfer &&
          !_apStarting) {
        _apSuspendedInBackground = false;
        _startTempAp();
      }
    }
  }

  void _syncTransferNotification(
    TransferSnapshot snap, {
    required bool isSender,
  }) {
    final name = snap.fileName ?? 'file';
    final now = DateTime.now().millisecondsSinceEpoch;
    final stateChanged = snap.state != _lastNotifState;
    if (snap.state == TransferState.completed ||
        snap.state == TransferState.cancelled ||
        snap.state == TransferState.failed ||
        snap.state == TransferState.declined) {
      _lastNotifState = snap.state;
      _lastNotifMs = now;
      final title = switch (snap.state) {
        TransferState.completed => isSender ? 'Sent $name' : 'Saved $name',
        TransferState.declined => 'Transfer rejected',
        TransferState.cancelled => 'Transfer cancelled',
        _ => 'Transfer failed',
      };
      final text = switch (snap.state) {
        TransferState.completed =>
          '${bytesLabel(snap.totalBytes)} · Verified & complete',
        _ => snap.error ?? _stateLabel(snap.state),
      };
      LocalApBridge.finishTransferNotification(title: title, text: text);
      return;
    }
    if (!stateChanged && now - _lastNotifMs < 350) return;
    _lastNotifState = snap.state;
    _lastNotifMs = now;
    final pct = (snap.progress * 100).round().clamp(0, 100);
    final verb = isSender ? 'Sending' : 'Receiving';
    final speed = snap.aggregateSpeedBps > 0
        ? ' · ${bytesLabel(snap.aggregateSpeedBps.round())}/s'
        : '';
    final indeterminate =
        snap.state == TransferState.preparing ||
        snap.state == TransferState.waitingApproval ||
        snap.state == TransferState.reconstructing ||
        snap.state == TransferState.verifying;
    LocalApBridge.updateTransferNotification(
      title: '$verb $name',
      text: indeterminate ? _stateLabel(snap.state) : '$pct%$speed',
      progress: pct,
      indeterminate: indeterminate,
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    LocalApBridge.setOnApLost(null);
    _disposeScanner();
    final active =
        _activeSendEngine != null || _activeReceiveEngine != null;
    if (!active) {
      _receiverServer?.close();
      LocalApBridge.stopTemporaryAp();
      LocalApBridge.clearTransferNotification();
    }
    hostCtrl.dispose();
    portCtrl.dispose();
    super.dispose();
  }

  void _ensureScanner() {
    if (!(Platform.isAndroid || Platform.isIOS)) return;
    _scannerCtrl ??= MobileScannerController(
      detectionSpeed: DetectionSpeed.normal,
      formats: const [BarcodeFormat.qrCode],
    );
  }

  void _disposeScanner() {
    _scannerCtrl?.dispose();
    _scannerCtrl = null;
  }

  bool get _isTransferActive {
    final s = ref.read(transferSnapshotProvider).state;
    return s == TransferState.preparing ||
        s == TransferState.waitingApproval ||
        s == TransferState.transferring ||
        s == TransferState.reconstructing ||
        s == TransferState.verifying;
  }

  Future<void> _loadHistory() async {
    final items = await TransferHistory.load();
    if (mounted) setState(() => _history = items);
  }

  Future<void> _recordHistory({
    required String fileName,
    required int sizeBytes,
    required String direction,
    required TransferState state,
    required int durationMs,
    required double peakBps,
  }) async {
    final status = switch (state) {
      TransferState.completed => 'completed',
      TransferState.declined => 'declined',
      TransferState.cancelled => 'cancelled',
      _ => 'failed',
    };
    final updated = await TransferHistory.add(
      TransferHistoryEntry(
        fileName: fileName,
        sizeBytes: sizeBytes,
        direction: direction,
        status: status,
        durationMs: durationMs,
        peakBps: peakBps,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (mounted) setState(() => _history = updated);
  }

  Future<void> _clearHistory() async {
    final ok = await AppDialog.confirm(
      context,
      title: 'Delete transfer history?',
      message:
          'This removes your recent Direct Share records from this device.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok) return;
    await TransferHistory.clear();
    if (mounted) {
      setState(() => _history = const []);
      notice(context, 'Transfer history deleted');
    }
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
    TransferState.waitingApproval => 'Waiting for approval…',
    TransferState.transferring => 'Transferring…',
    TransferState.reconstructing => 'Combining chunks…',
    TransferState.verifying => 'Verifying SHA-256…',
    TransferState.paused => 'Paused',
    TransferState.completed => 'Completed',
    TransferState.declined => 'Rejected',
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

  void _clearStickyResultIfIdle() {
    if (!_isTransferActive &&
        _activeSendEngine == null &&
        _activeReceiveEngine == null) {
      final s = ref.read(transferSnapshotProvider).state;
      if (s == TransferState.completed ||
          s == TransferState.cancelled ||
          s == TransferState.failed ||
          s == TransferState.declined) {
        ref.read(transferSnapshotProvider.notifier).state =
            const TransferSnapshot();
        _lastElapsed = null;
      }
    }
  }

  Future<void> _enterReceiveMode() async {
    _disposeScanner();
    _clearStickyResultIfIdle();
    await LocalApBridge.disconnectFromAp();
    if (!mounted) return;
    setState(() {
      _mode = _ShareMode.receive;
      _stopAfterActiveTransfer = false;
      _allowLanFallback = false;
      _qrMorphing = false;
      _apConnectedLabel = null;
    });
    if (!receiving) {
      await _startReceiving();
    }
  }

  Future<void> _enterSendMode() async {
    _disposeScanner(); // Never start camera until user taps Scan QR tab.
    _clearStickyResultIfIdle();
    setState(() {
      _mode = _ShareMode.send;
      _sendTab = 0;
    });
    await _scanDevices();
  }

  Future<void> _handleBack() async {
    _clearStickyResultIfIdle();
    if (_mode == _ShareMode.receive) {
      if (_isTransferActive || _activeReceiveEngine != null) {
        _stopAfterActiveTransfer = true;
        setState(() => _mode = _ShareMode.landing);
        notice(
          context,
          'Transfer active — receiving will stop once finished',
        );
      } else {
        await _stopReceiving();
        if (mounted) setState(() => _mode = _ShareMode.landing);
      }
      return;
    }
    if (_mode == _ShareMode.send) {
      _disposeScanner();
      if (!_isTransferActive && _activeSendEngine == null) {
        await LocalApBridge.disconnectFromAp();
        _lastPairingToken = null;
        _lastPickedFile = null;
      }
      if (!mounted) return;
      setState(() {
        _mode = _ShareMode.landing;
        _pickingFile = false;
        _pickStatus = null;
        _pickProgress = null;
        _apConnectedLabel = null;
      });
    }
  }

  Future<void> _startTempAp({bool force = false}) async {
    if (_apStarting && !force) return;
    setState(() {
      _apStarting = true;
      _allowLanFallback = false;
      _qrMorphing = false;
      _qrOverlayReason = 'Creating sharing point…';
    });
    final info = await LocalApBridge.startTemporaryAp();
    if (!mounted) return;
    // Keep _apStarting = true while waiting for the AP IP and refreshing the QR token
    // so the QR sharpens ONCE with the final AP credentials and never mutates afterward.
    if (info.active && receiving) {
      _apInfo = info;
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted) return;
      if (receiving) {
        await _refreshPairingToken();
      }
    }
    if (!mounted) return;
    setState(() {
      _apInfo = info;
      _apStarting = false;
    });
  }

  Future<void> _regenerateQrWithMorph() async {
    if (_qrMorphing) return;
    final reduced = mounted && MediaQuery.disableAnimationsOf(context);
    setState(() {
      _qrMorphing = true;
      _qrOverlayReason = 'Refreshing QR…';
    });
    if (!reduced) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (!mounted) return;
    await _refreshPairingToken(forceLan: _allowLanFallback);
    if (!mounted) return;
    if (!reduced) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (mounted) {
      setState(() => _qrMorphing = false);
    }
  }

  Future<void> _enableLanFallback() async {
    if (_qrMorphing) return;
    final reduced = mounted && MediaQuery.disableAnimationsOf(context);
    setState(() {
      _qrMorphing = true;
      _qrOverlayReason = 'Switching to same Wi-Fi…';
    });
    await _refreshPairingToken(forceLan: true);
    if (!mounted) return;
    if (!reduced) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    if (mounted) {
      setState(() {
        _allowLanFallback = true;
        _qrMorphing = false;
      });
    }
  }

  Future<void> _refreshPairingToken({bool forceLan = false}) async {
    final useAp = !forceLan && _apInfo?.active == true;
    final apHost = useAp ? _apInfo?.host : null;
    final primaryHost = (apHost != null && apHost.isNotEmpty)
        ? apHost
        : await UsbTransportHelper.detectPreferredHost(preferAp: useAp);
    final token = PairingToken.create(
      host: primaryHost,
      port: LanDiscovery.defaultTransferPort,
      deviceName: _localDeviceName(),
      apSsid: useAp ? _apInfo?.ssid : null,
      apPassword: useAp ? _apInfo?.password : null,
    );
    if (mounted) {
      setState(() => _activePairingToken = token);
    }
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

  Future<void> _openOptionsSheet() async {
    final caps = ref.read(localCapabilitiesProvider).valueOrNull;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => Consumer(
        builder: (context, ref, _) {
          final cfg = ref.watch(transferConfigProvider);
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Space.md,
                0,
                Space.md,
                Space.md,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Transfer options',
                    style: context.type.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (caps != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      'Best mode: ${caps.recommendedMethod}',
                      style: context.mutedCaption,
                    ),
                  ],
                  const SizedBox(height: Space.xs),
                  CheckboxListTile(
                    value: cfg.wifiEnabled,
                    title: const Text('Wi-Fi LAN / Temp AP'),
                    subtitle: Text(
                      caps != null
                          ? '${caps.wifiStandard}${caps.wifiFreqMhz >= 5000 ? ' · 5 GHz' : ''}'
                          : 'Use local Wi-Fi links',
                    ),
                    onChanged: (v) =>
                        ref.read(transferConfigProvider.notifier).state = cfg
                            .copyWith(wifiEnabled: v ?? cfg.wifiEnabled),
                  ),
                  CheckboxListTile(
                    value: cfg.usbEnabled,
                    title: const Text('USB cable'),
                    subtitle: Text(
                      caps != null
                          ? '${caps.usbVersion} detected'
                          : 'Use direct USB tunnel when plugged in',
                    ),
                    onChanged: (v) =>
                        ref.read(transferConfigProvider.notifier).state = cfg
                            .copyWith(usbEnabled: v ?? cfg.usbEnabled),
                  ),
                  CheckboxListTile(
                    value: cfg.turboWireSpeed,
                    title: const Text('Turbo (wire speed)'),
                    subtitle: const Text(
                      'Encrypted handshake + checksummed raw chunks',
                    ),
                    onChanged: (v) =>
                        ref.read(transferConfigProvider.notifier).state = cfg
                            .copyWith(turboWireSpeed: v ?? cfg.turboWireSpeed),
                  ),
                  CheckboxListTile(
                    value: cfg.autoCompress,
                    title: const Text('Auto-compress'),
                    subtitle: const Text(
                      'Speeds up logs & documents; skips photos/video',
                    ),
                    onChanged: (v) =>
                        ref.read(transferConfigProvider.notifier).state = cfg
                            .copyWith(autoCompress: v ?? cfg.autoCompress),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<bool> _confirmIncomingFile(TransferManifest manifest) async {
    if (!mounted) return true;
    final caps = ref.read(localCapabilitiesProvider).valueOrNull;
    final senderMbps = manifest.estimatedMaxMbps;
    final localMbps = caps?.estimatedMaxMbps;
    final effectiveMbps = (senderMbps != null && localMbps != null)
        ? (senderMbps < localMbps ? senderMbps : localMbps)
        : (senderMbps ?? localMbps);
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
              _InfoRow(label: 'Security', value: 'PIN $pin'),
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

  Future<void> _onQrDetected(BarcodeCapture capture) async {
    if (_qrHandling || _sendTab != 1) return;
    final raw = capture.barcodes.firstOrNull?.rawValue;
    if (raw == null || raw.isEmpty) return;
    final token = PairingToken.tryParse(raw);
    if (token == null) return;
    _qrHandling = true;
    HapticFeedback.mediumImpact();
    // Release camera immediately while pairing / picking file.
    _disposeScanner();
    setState(() => _sendTab = 0);
    try {
      await _sendWithPairingToken(token);
    } finally {
      await Future<void>.delayed(const Duration(seconds: 2));
      _qrHandling = false;
    }
  }

  Future<void> _sendWithPairingToken(PairingToken token) async {
    if (token.isExpired) {
      notice(context, 'QR pairing data expired. Refresh QR on the receiver.');
      return;
    }
    _lastPairingToken = token;
    if (token.apSsid != null && token.apSsid!.isNotEmpty) {
      if (Platform.isAndroid) {
        setState(() => _apConnectedLabel = null);
        notice(context, 'Connecting to receiver AP (${token.apSsid})…');
        final joined = await LocalApBridge.connectToAp(
          ssid: token.apSsid!,
          password: token.apPassword ?? '',
        );
        if (!mounted) return;
        if (joined) {
          HapticFeedback.lightImpact();
          setState(() => _apConnectedLabel = 'Connected to ${token.apSsid}');
        } else {
          notice(
            context,
            'Could not auto-join ${token.apSsid}. Trying current LAN / USB…',
          );
        }
      } else {
        notice(
          context,
          'Join Wi-Fi "${token.apSsid}" if on a separate network, then retry.',
        );
      }
    } else {
      await LocalApBridge.disconnectFromAp();
      if (mounted) setState(() => _apConnectedLabel = null);
    }
    await _sendFileTo(token.host, token.port, pairingToken: token);
  }

  Future<void> _sendFileTo(
    String host,
    int port, {
    PairingToken? pairingToken,
  }) async {
    if (_pickingFile) return;
    if (pairingToken == null) {
      // Sending via Nearby or Manual — release any stale QR AP binding so LAN routes normally.
      _lastPairingToken = null;
      await LocalApBridge.disconnectFromAp();
      if (mounted && _apConnectedLabel != null) {
        setState(() => _apConnectedLabel = null);
      }
    }
    if (!mounted) return;
    setState(() {
      _pickingFile = true;
      _pickStatus = 'Opening file picker…';
      _pickProgress = null;
    });
    String? pickedPath;
    String? pickedName;
    int pickedSize = 0;
    try {
      if (Platform.isAndroid) {
        try {
          final fast = await LocalApBridge.pickFileFast(
            onProgress: (copied, total, name) {
              if (!mounted) return;
              setState(() {
                _pickStatus =
                    'Importing $name (${bytesLabel(copied)}${total > 0 ? ' / ${bytesLabel(total)}' : ''})…';
                _pickProgress = total > 0
                    ? (copied / total).clamp(0.0, 1.0)
                    : null;
              });
            },
          );
          if (fast == null) return;
          pickedPath = fast.path;
          pickedName = fast.name;
          pickedSize = fast.size;
        } on PlatformException catch (e) {
          if (e.code == 'UNAVAILABLE') {
            final picked = await FilePicker.platform.pickFiles();
            if (picked == null || picked.files.single.path == null) return;
            pickedPath = picked.files.single.path!;
            pickedName = picked.files.single.name;
            pickedSize = picked.files.single.size;
          } else {
            if (mounted) {
              notice(context, e.message ?? 'Could not read selected file.');
            }
            return;
          }
        }
      } else {
        final picked = await FilePicker.platform.pickFiles();
        if (picked == null || picked.files.single.path == null) return;
        pickedPath = picked.files.single.path!;
        pickedName = picked.files.single.name;
        pickedSize = picked.files.single.size;
      }
      if (!mounted) return;
      final file = File(pickedPath);
      final fileName = pickedName;
      final fileSize = pickedSize > 0 ? pickedSize : await file.length();
      setState(() {
        _pickingFile = false;
        _pickStatus = null;
        _pickProgress = null;
      });
      await _startPickedFileTransfer(
        host,
        port,
        file,
        fileName,
        fileSize,
        pairingToken: pairingToken,
      );
    } finally {
      if (mounted && _pickingFile) {
        setState(() {
          _pickingFile = false;
          _pickStatus = null;
          _pickProgress = null;
        });
      }
    }
  }

  String _describeConnectError(Object error) {
    if (error is TimeoutException) return 'Connection timed out';
    final msg = error.toString().toLowerCase();
    if (msg.contains('connection refused') || msg.contains('errno = 111') || msg.contains('errno = 61')) {
      return 'Connection refused';
    }
    if (msg.contains('network is unreachable') || msg.contains('errno = 101')) {
      return 'Network unreachable';
    }
    if (msg.contains('no route to host') || msg.contains('errno = 113')) {
      return 'No route to host';
    }
    if (msg.contains('timed out')) return 'Connection timed out';
    return 'Unreachable';
  }

  Future<void> _startPickedFileTransfer(
    String host,
    int port,
    File file,
    String fileName,
    int fileSize, {
    PairingToken? pairingToken,
  }) async {
    final config = ref.read(transferConfigProvider);
    final caps = ref.read(localCapabilitiesProvider).valueOrNull;

    _lastTarget = (host, port);
    _lastPickedFile = (file, fileName, fileSize);
    if (pairingToken != null) _lastPairingToken = pairingToken;
    peakSpeedBps = 0;
    _lastElapsed = null;
    final sw = Stopwatch()..start();
    ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
      state: TransferState.preparing,
      fileName: fileName,
      totalBytes: fileSize,
      stageIndex: 0,
      stageTitle: 'Connecting to receiver…',
      stageDetail:
          'Opening Wi-Fi / USB streams to $host:$port · Next: Chunking & X25519 handshake',
    );

    final links = <TransferLink>[];
    var nextId = 1;
    try {
      String? lastConnErr;
      final effectiveToken = pairingToken ?? _lastPairingToken;
      final hasApToken =
          effectiveToken?.apSsid != null && effectiveToken!.apSsid!.isNotEmpty;
      final candidateHosts = <String>[host];
      if (hasApToken) {
        if (!candidateHosts.contains('192.168.49.1')) {
          candidateHosts.add('192.168.49.1');
        }
        if (!candidateHosts.contains('192.168.43.1')) {
          candidateHosts.add('192.168.43.1');
        }
      }
      var connectedHost = host;
      for (var attempt = 0; attempt < 3 && links.isEmpty; attempt++) {
        if (attempt > 0) {
          final delayMs = attempt == 1 ? 450 : 900;
          if (mounted) {
            ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
              state: TransferState.preparing,
              fileName: fileName,
              totalBytes: fileSize,
              stageIndex: 0,
              stageTitle: 'Retrying connection (${attempt + 1}/3)…',
              stageDetail: hasApToken && attempt == 1 && Platform.isAndroid
                  ? 'Re-joining ${effectiveToken.apSsid}…'
                  : 'Probing $host:$port · Next: Chunking & X25519 handshake',
            );
          }
          if (hasApToken && attempt == 1 && Platform.isAndroid) {
            final rejoined = await LocalApBridge.connectToAp(
              ssid: effectiveToken.apSsid!,
              password: effectiveToken.apPassword ?? '',
            );
            if (mounted && rejoined) {
              setState(
                () => _apConnectedLabel = 'Connected to ${effectiveToken.apSsid}',
              );
            }
          }
          await Future<void>.delayed(Duration(milliseconds: delayMs));
        }

        final targets = attempt == 0 ? [host] : candidateHosts;
        for (final targetHost in targets) {
          if (links.isNotEmpty) break;
          final connectJobs = <Future<TransferLink?>>[];
          if (config.wifiEnabled) {
            final recommended =
                caps?.recommendedStreams ?? config.parallelStreamsPerLink;
            final count = (recommended > config.parallelStreamsPerLink
                    ? recommended
                    : config.parallelStreamsPerLink)
                .clamp(1, 8);
            for (var i = 0; i < count; i++) {
              final id = nextId++;
              connectJobs.add(
                TcpTransferLink.connect(
                  id: id,
                  medium: TransferMedium.wifi,
                  host: targetHost,
                  port: port,
                  timeout: const Duration(seconds: 3),
                ).then<TransferLink?>(
                  (l) => l,
                  onError: (Object e) {
                    lastConnErr ??= _describeConnectError(e);
                    return null;
                  },
                ),
              );
            }
          }
          if (config.usbEnabled &&
              targetHost != UsbTransportHelper.adbTunnelHost) {
            final usbStreams = (caps?.hasUsb3 == true) ? 4 : 2;
            for (var i = 0; i < usbStreams; i++) {
              final id = nextId++;
              connectJobs.add(
                TcpTransferLink.connect(
                  id: id,
                  medium: TransferMedium.usb,
                  host: UsbTransportHelper.adbTunnelHost,
                  port: UsbTransportHelper.adbTunnelPort,
                  timeout: const Duration(milliseconds: 900),
                ).then<TransferLink?>(
                  (l) => l,
                  onError: (Object e) {
                    lastConnErr ??= _describeConnectError(e);
                    return null;
                  },
                ),
              );
            }
          }
          final results = await Future.wait(connectJobs);
          for (final l in results) {
            if (l != null) links.add(l);
          }
          if (links.isNotEmpty) {
            connectedHost = targetHost;
          }
        }
      }
      if (links.isEmpty) {
        final reason = lastConnErr != null ? ' ($lastConnErr)' : '';
        ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
          state: TransferState.failed,
          fileName: fileName,
          totalBytes: fileSize,
          error:
              'Could not connect to $host:$port$reason. Make sure both devices are on the same Wi-Fi/AP (or USB) and the receiver is open.',
        );
        await _recordHistory(
          fileName: fileName,
          sizeBytes: fileSize,
          direction: 'sent',
          state: TransferState.failed,
          durationMs: sw.elapsedMilliseconds,
          peakBps: 0,
        );
        if (mounted) {
          notice(context, 'Could not connect to $host:$port$reason');
        }
        return;
      }
      _lastTarget = (connectedHost, port);

      final wifiOnly = links.every((l) => l.medium == TransferMedium.wifi);
      final fastLink =
          (caps?.hasUsb3 == true) || (caps?.hasWifi6OrEthernet == true);
      final is5Ghz = (caps?.wifiFreqMhz ?? 0) >= 5000;
      final effectiveInFlightBytes = fastLink
          ? (Platform.isAndroid ? 16 * 1024 * 1024 : 32 * 1024 * 1024)
          : wifiOnly
          ? (is5Ghz
                ? (Platform.isAndroid ? 12 * 1024 * 1024 : 24 * 1024 * 1024)
                : (Platform.isAndroid ? 6 * 1024 * 1024 : 12 * 1024 * 1024))
          : config.maxInFlightMb * 1024 * 1024;
      // Measured optimum: 1 MB chunks beat 4 MB on high-speed multi-stream Rust DP
      // (514 vs 428 MB/s raw, 443 vs 349 MB/s encrypted, and lower tail latency).
      final overrideChunkBytes = 1024 * 1024;

      final sendEngine = MultiPathEngine(
        onSnapshot: (snap) {
          _syncTransferNotification(snap, isSender: true);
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
        localName: _localDeviceName(),
        estimatedMaxMbps: caps?.estimatedMaxMbps,
      );
      sw.stop();
      await _recordHistory(
        fileName: result.fileName ?? fileName,
        sizeBytes: result.totalBytes > 0 ? result.totalBytes : fileSize,
        direction: 'sent',
        state: result.state,
        durationMs: sw.elapsedMilliseconds,
        peakBps: peakSpeedBps,
      );
      if (mounted) {
        setState(() => _lastElapsed = sw.elapsed);
        // Keep the result card visible until the user navigates away or taps Dismiss.
        notice(
          context,
          switch (result.state) {
            TransferState.completed =>
              'Sent ${result.fileName} in ${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s',
            TransferState.declined => 'Receiver rejected the file',
            TransferState.cancelled => result.error ?? 'Transfer cancelled',
            _ => result.error ?? 'Connection lost — transfer ended',
          },
        );
      }
    } catch (e) {
      sw.stop();
      ref.read(transferSnapshotProvider.notifier).state = TransferSnapshot(
        state: TransferState.failed,
        fileName: fileName,
        error: 'Connection dropped: $e',
      );
      await _recordHistory(
        fileName: fileName,
        sizeBytes: fileSize,
        direction: 'sent',
        state: TransferState.failed,
        durationMs: sw.elapsedMilliseconds,
        peakBps: peakSpeedBps,
      );
      if (mounted) notice(context, 'Connection dropped');
    } finally {
      _activeSendEngine = null;
      for (final l in links) {
        await l.close();
      }
    }
  }

  Future<void> _startReceiving() async {
    if (receiving) return;
    if (Platform.isAndroid) {
      setState(() => _apStarting = true);
    }
    try {
      final server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        LanDiscovery.defaultTransferPort,
        shared: true,
      );
      final config = ref.read(transferConfigProvider);
      final caps = await ref.read(localCapabilitiesProvider.future);
      final outDir = await _resolveOutputDir();
      _receiverServer = server;
      var linkId = 1;
      // Attach accept handler BEFORE advertising QR/beacon so early senders never race setup.
      server.listen(
        (socket) {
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
              _syncTransferNotification(snap, isSender: false);
              // Pause UDP discovery beacons during active wireless streaming to reduce radio chatter.
              if (snap.state == TransferState.transferring) {
                ref.read(lanDiscoveryProvider).stopReceivingBeacon();
              }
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
                localName: _localDeviceName(),
                onApprovalRequest: _confirmIncomingFile,
              )
              .then((result) async {
                recvSw.stop();
                await _recordHistory(
                  fileName: result.fileName ?? 'file',
                  sizeBytes: result.totalBytes,
                  direction: 'received',
                  state: result.state,
                  durationMs: recvSw.elapsedMilliseconds,
                  peakBps: peakSpeedBps,
                );
                if (mounted) {
                  setState(() => _lastElapsed = recvSw.elapsed);
                  // Keep result card visible until the user leaves this page or taps Dismiss.
                  notice(
                    context,
                    switch (result.state) {
                      TransferState.completed =>
                        'Saved ${result.fileName} (${(recvSw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s)',
                      TransferState.declined => 'Rejected ${result.fileName}',
                      TransferState.cancelled => result.error ?? 'Transfer cancelled',
                      _ => result.error ?? 'Connection lost',
                    },
                  );
                }
              })
              .whenComplete(() {
                if (identical(_activeReceiveEngine, engine)) {
                  _activeReceiveEngine = null;
                }
                if (_stopAfterActiveTransfer || _appInBackground) {
                  _stopAfterActiveTransfer = false;
                  _stopReceiving();
                } else if (receiving) {
                  // Resume LAN discovery beacon once the radio is idle again.
                  ref.read(lanDiscoveryProvider).startReceivingBeacon(
                    localId: ref.read(transferDeviceIdProvider),
                    localName: _localDeviceName(),
                    transferPort: LanDiscovery.defaultTransferPort,
                    mediums: ref.read(transferConfigProvider).enabledMediums,
                    maxEstimatedMbps: caps.estimatedMaxMbps,
                    hasUsb3: caps.hasUsb3,
                    cpuCores: caps.cpuCores,
                  );
                }
              });
        },
        onError: (_) {},
      );
      await _refreshPairingToken();
      await ref.read(lanDiscoveryProvider).startReceivingBeacon(
        localId: ref.read(transferDeviceIdProvider),
        localName: _localDeviceName(),
        transferPort: LanDiscovery.defaultTransferPort,
        mediums: config.enabledMediums,
        maxEstimatedMbps: caps.estimatedMaxMbps,
        hasUsb3: caps.hasUsb3,
        cpuCores: caps.cpuCores,
      );
      if (mounted) {
        setState(() => receiving = true);
      }
      // Kick off temporary Wi-Fi AP creation in parallel (conflict-safe).
      _startTempAp(force: true);
    } catch (e) {
      if (mounted) {
        setState(() => _apStarting = false);
        notice(context, 'Could not start receiver: $e');
      }
    }
  }

  Future<void> _stopReceiving() async {
    _activeReceiveEngine?.cancel(cancelledBy: _localDeviceName());
    _activeReceiveEngine = null;
    _activePairingToken = null;
    _apInfo = null;
    _apStarting = false;
    _qrMorphing = false;
    _allowLanFallback = false;
    await _receiverServer?.close();
    _receiverServer = null;
    ref.read(lanDiscoveryProvider).stopReceivingBeacon();
    await LocalApBridge.stopTemporaryAp();
    if (mounted) setState(() => receiving = false);
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(transferConfigProvider);
    final snap = ref.watch(transferSnapshotProvider);
    final peers = ref.watch(discoveredPeersProvider).valueOrNull ?? const [];
    final caps = ref.watch(localCapabilitiesProvider).valueOrNull;

    final title = switch (_mode) {
      _ShareMode.landing => 'Direct Share',
      _ShareMode.receive => 'Receive',
      _ShareMode.send => 'Send',
    };
    final subtitle = switch (_mode) {
      _ShareMode.landing => 'Fast local sharing over Wi-Fi & USB.',
      _ShareMode.receive => 'Scan QR or stay visible on local Wi-Fi.',
      _ShareMode.send => 'Pick a nearby receiver or scan its QR.',
    };

    final showProgress = snap.state != TransferState.idle;

    return PopScope(
      canPop: _mode == _ShareMode.landing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _mode != _ShareMode.landing) {
          _handleBack();
        }
      },
      child: AppPage(
        title: title,
        subtitle: subtitle,
        leading: _mode != _ShareMode.landing
            ? AppIconButton(
                label: 'Back to Direct Share',
                icon: AppIcons.back,
                onPressed: _handleBack,
              )
            : null,
        actions: [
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
          else if (_mode == _ShareMode.receive)
            AppIconButton(
              label: _apFailed ? 'Retry sharing point' : 'Refresh QR',
              icon: AppIcons.refresh,
              onPressed: (_apStarting || _qrMorphing)
                  ? null
                  : () async {
                      if (_apFailed) {
                        await _startTempAp(force: true);
                      } else {
                        await _regenerateQrWithMorph();
                      }
                    },
            )
          else
            AppIconButton(
              label: 'Refresh capabilities',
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
            _buildCompactBar(context, caps, config),
            AppCard(
              onTap: _enterReceiveMode,
              padding: const EdgeInsets.all(Space.lg),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: context.tokens.mint.withValues(alpha: 0.25),
                      borderRadius: Corners.thumb,
                    ),
                    child: Icon(
                      AppIcons.download,
                      color: context.colors.onSurface,
                      size: 24,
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
                              ? 'Active · Port ${LanDiscovery.defaultTransferPort}'
                              : 'Auto-starts temporary AP & pairing QR',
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
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: context.colors.primaryContainer,
                      borderRadius: Corners.thumb,
                    ),
                    child: Icon(
                      AppIcons.share,
                      color: context.colors.onPrimaryContainer,
                      size: 24,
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
                          'Discover receivers, scan QR, or enter IP',
                          style: context.mutedCaption,
                        ),
                      ],
                    ),
                  ),
                  const Icon(AppIcons.forward, size: 20),
                ],
              ),
            ),
            if (showProgress) _buildProgressCard(context, snap),
            _buildHistorySection(context),
          ] else if (_mode == _ShareMode.receive) ...[
            _buildCompactBar(context, caps, config),
            _buildApStatusBanner(context),
            if (_activePairingToken != null)
              AppCard(
                padding: const EdgeInsets.all(Space.md),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (_apFailed)
                          Icon(
                            AppIcons.warning,
                            size: 14,
                            color: context.colors.error,
                          )
                        else if (!_apReady || !receiving)
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: context.tokens.mint,
                            ),
                          ),
                        const SizedBox(width: Space.xs),
                        Text(
                          !receiving
                              ? 'Starting receiver…'
                              : _apStarting
                              ? 'Initializing sharing point…'
                              : _qrMorphing
                              ? 'Refreshing QR…'
                              : _apFailed
                              ? 'Sharing point unavailable'
                              : _allowLanFallback
                              ? 'Ready on same Wi-Fi · Port ${LanDiscovery.defaultTransferPort}'
                              : 'Ready to scan · Port ${LanDiscovery.defaultTransferPort}',
                          style: context.type.labelLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.md),
                    RepaintBoundary(
                      child: TweenAnimationBuilder<double>(
                        tween: Tween<double>(end: _apReady && receiving ? 0.0 : 1.0),
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : const Duration(milliseconds: 360),
                        curve: Curves.easeOutCubic,
                        builder: (ctx, blurT, child) {
                          final sigma = blurT * 11.0;
                          final scale = 1.0 - (blurT * 0.05);
                          return Stack(
                            alignment: Alignment.center,
                            children: [
                              Transform.scale(
                                scale: scale,
                                child: ImageFiltered(
                                  imageFilter: ImageFilter.blur(
                                    sigmaX: sigma,
                                    sigmaY: sigma,
                                  ),
                                  child: Opacity(
                                    opacity: 1.0 - (blurT * 0.45),
                                    child: child,
                                  ),
                                ),
                              ),
                              if (blurT > 0.02 && _apFailed)
                                Opacity(
                                  opacity: blurT.clamp(0.0, 1.0),
                                  child: Container(
                                    constraints: const BoxConstraints(maxWidth: 232),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: Space.md,
                                      vertical: Space.sm + 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: ctx.colors.surface.withValues(alpha: 0.96),
                                      borderRadius: Corners.card,
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.10),
                                          blurRadius: 14,
                                        ),
                                      ],
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          AppIcons.warning,
                                          size: 24,
                                          color: ctx.colors.error,
                                        ),
                                        const SizedBox(height: Space.xs),
                                        Text(
                                          'Temporary AP failed',
                                          style: ctx.type.labelLarge?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                          textAlign: TextAlign.center,
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          'QR stays locked until ready',
                                          style: ctx.mutedCaption,
                                          textAlign: TextAlign.center,
                                        ),
                                        const SizedBox(height: Space.xs),
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          alignment: WrapAlignment.center,
                                          children: [
                                            FilledButton.tonal(
                                              onPressed: () => _startTempAp(force: true),
                                              child: const Text('Retry AP'),
                                            ),
                                            TextButton(
                                              onPressed: _enableLanFallback,
                                              child: const Text('Use same Wi-Fi'),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              else if (blurT > 0.02)
                                IgnorePointer(
                                  child: Opacity(
                                    opacity: blurT.clamp(0.0, 1.0),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: Space.md,
                                        vertical: Space.sm,
                                      ),
                                      decoration: BoxDecoration(
                                        color: ctx.colors.surface.withValues(alpha: 0.92),
                                        borderRadius: Corners.card,
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(alpha: 0.08),
                                            blurRadius: 12,
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const SizedBox(
                                            width: 24,
                                            height: 24,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2.5,
                                            ),
                                          ),
                                          const SizedBox(height: Space.xs),
                                          Text(
                                            !receiving
                                                ? 'Starting listener…'
                                                : _qrOverlayReason,
                                            style: ctx.type.labelLarge?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            'QR unlocks when ready',
                                            style: ctx.mutedCaption,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                        child: Container(
                          padding: const EdgeInsets.all(Space.sm),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: Corners.card,
                          ),
                          child: QrImageView(
                            data: _activePairingToken!.toUriString(),
                            version: QrVersions.auto,
                            size: 200,
                            backgroundColor: Colors.white,
                            eyeStyle: const QrEyeStyle(
                              eyeShape: QrEyeShape.square,
                              color: Color(0xFF141218),
                            ),
                            dataModuleStyle: const QrDataModuleStyle(
                              dataModuleShape: QrDataModuleShape.square,
                              color: Color(0xFF141218),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: Space.sm),
                    Text(
                      _activePairingToken!.deviceName ?? _localDeviceName(),
                      style: context.type.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _apFailed
                          ? 'Retry AP or choose Use same Wi-Fi'
                          : _allowLanFallback
                          ? '${_activePairingToken!.host}:${_activePairingToken!.port} · Same Wi-Fi'
                          : '${_activePairingToken!.host}:${_activePairingToken!.port}'
                                '${_apInfo?.active == true && _apInfo?.ssid != null ? ' · AP: ${_apInfo!.ssid}' : ''}',
                      style: context.mutedCaption,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Space.sm),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TextButton.icon(
                          onPressed: !_apReady || !receiving
                              ? null
                              : () {
                                  Clipboard.setData(
                                    ClipboardData(
                                      text: _activePairingToken!.toUriString(),
                                    ),
                                  );
                                  notice(context, 'QR pairing data copied (3 min TTL)');
                                },
                          icon: const Icon(AppIcons.copy, size: 16),
                          label: const Text('Copy QR data'),
                        ),
                        const SizedBox(width: Space.xs),
                        TextButton.icon(
                          onPressed: !_apReady || !receiving
                              ? null
                              : _regenerateQrWithMorph,
                          icon: const Icon(AppIcons.refresh, size: 16),
                          label: const Text('New QR'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (showProgress) _buildProgressCard(context, snap),
          ] else ...[
            _buildCompactBar(context, caps, config),
            if (_apConnectedLabel != null)
              _ConnectionRippleBanner(
                key: ValueKey('ap-$_apConnectedLabel'),
                label: _apConnectedLabel!,
                subtitle: 'Direct wireless link established',
              ),
            if (_pickingFile)
              AppCard(
                padding: const EdgeInsets.all(Space.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: Space.sm),
                        Expanded(
                          child: Text(
                            _pickStatus ?? 'Preparing selected file…',
                            style: context.type.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.sm),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: LinearProgressIndicator(
                        value: _pickProgress,
                        minHeight: 6,
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    Text(
                      _pickProgress != null
                          ? 'Preparing local cache copy · Next: Connect & encrypt'
                          : 'Local files open instantly without copying · Next: Connect & encrypt',
                      style: context.mutedCaption,
                    ),
                  ],
                ),
              ),
            if (showProgress) _buildProgressCard(context, snap),
            _buildSendConnectCard(context, peers, caps),
          ],
        ],
      ),
    );
  }

  /// Single-line minimalistic speed/hardware badge + checkbox options menu icon.
  Widget _buildCompactBar(
    BuildContext context,
    DeviceCapabilities? caps,
    TransferConfig config,
  ) {
    final enabledCount = [
      config.wifiEnabled,
      config.usbEnabled,
      config.turboWireSpeed,
      config.autoCompress,
    ].where((e) => e).length;
    final hwLabel = caps != null
        ? '~${caps.estimatedMaxMbps.round()} MB/s · ${caps.usbVersion} · ${caps.wifiStandard}'
        : 'Detecting hardware…';

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: StatusPill(
              hwLabel,
              tone: caps != null && (caps.hasUsb3 || caps.hasWifi6OrEthernet)
                  ? StatusTone.healthy
                  : StatusTone.neutral,
            ),
          ),
        ),
        const SizedBox(width: Space.xs),
        Badge(
          label: Text('$enabledCount'),
          isLabelVisible: enabledCount > 0,
          child: AppIconButton(
            label: 'Transfer options',
            icon: AppIcons.settings,
            onPressed: _openOptionsSheet,
          ),
        ),
      ],
    );
  }

  Widget _buildSendConnectCard(
    BuildContext context,
    List<TransferPeer> peers,
    DeviceCapabilities? caps,
  ) {
    final isMobile = Platform.isAndroid || Platform.isIOS;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<int>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment<int>(
                value: 0,
                icon: Icon(AppIcons.share, size: 17),
                label: Text('Nearby'),
              ),
              ButtonSegment<int>(
                value: 1,
                icon: Icon(AppIcons.scanner, size: 17),
                label: Text('Scan QR'),
              ),
              ButtonSegment<int>(
                value: 2,
                icon: Icon(AppIcons.edit, size: 17),
                label: Text('Manual'),
              ),
            ],
            selected: {_sendTab},
            onSelectionChanged: (sel) {
              final next = sel.first;
              setState(() => _sendTab = next);
              if (next == 1) {
                _ensureScanner();
              } else {
                _disposeScanner();
              }
            },
          ),
          const SizedBox(height: Space.md),
          if (_sendTab == 0) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Nearby receivers',
                        style: context.type.titleMedium,
                      ),
                      Text(
                        scanning
                            ? 'Scanning for 4s…'
                            : peers.isEmpty
                            ? 'Tap Refresh to find devices'
                            : '${peers.length} found',
                        style: context.mutedCaption,
                      ),
                    ],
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
            const SizedBox(height: Space.sm),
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
                        'Looking for devices in Receive mode…',
                        style: context.mutedCaption,
                      ),
                    ),
                  ],
                ),
              )
            else if (peers.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.xs),
                child: Text(
                  'Open Direct Share → Receive on the other device, then tap Refresh.',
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
                            width: 40,
                            height: 40,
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
                              size: 20,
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
                                Text(
                                  '${p.isReceiving ? 'Ready · ' : ''}${p.host}'
                                  '${p.maxEstimatedMbps != null ? ' · ~${(caps != null ? (p.maxEstimatedMbps! < caps.estimatedMaxMbps ? p.maxEstimatedMbps! : caps.estimatedMaxMbps) : p.maxEstimatedMbps!).round()} MB/s' : ''}',
                                  style: context.mutedCaption,
                                ),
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
          ] else if (_sendTab == 1) ...[
            if (isMobile) ...[
              Builder(
                builder: (_) {
                  _ensureScanner();
                  return ClipRRect(
                    borderRadius: Corners.card,
                    child: SizedBox(
                      height: 240,
                      width: double.infinity,
                      child: MobileScanner(
                        controller: _scannerCtrl,
                        onDetect: _onQrDetected,
                        errorBuilder: (ctx, err) => Container(
                          color: ctx.colors.surfaceContainer,
                          padding: const EdgeInsets.all(Space.md),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                AppIcons.camera,
                                size: 32,
                                color: ctx.colors.onSurfaceVariant,
                              ),
                              const SizedBox(height: Space.xs),
                              Text(
                                'Camera permission is needed to scan QR codes.',
                                style: ctx.mutedCaption,
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: Space.xs),
                              TextButton(
                                onPressed: () =>
                                    LocalApBridge.openSettings('permissions'),
                                child: const Text('Open settings'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: Space.xs),
              Text(
                'Point the camera at the receiver’s QR code to auto-connect.',
                style: context.mutedCaption,
                textAlign: TextAlign.center,
              ),
            ] else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: Space.md),
                child: Column(
                  children: [
                    Icon(
                      AppIcons.scanner,
                      size: 36,
                      color: context.colors.onSurfaceVariant,
                    ),
                    const SizedBox(height: Space.xs),
                    Text(
                      'Camera QR scanning is available on mobile.\nUse Nearby or Manual on Desktop.',
                      style: context.mutedCaption,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
          ] else ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  flex: 2,
                  child: AppTextField(
                    label: 'Host IP',
                    hint: '192.168.x.x',
                    controller: hostCtrl,
                  ),
                ),
                const SizedBox(width: Space.sm),
                SizedBox(
                  width: 108,
                  child: AppTextField(
                    label: 'Port',
                    hint: '${LanDiscovery.defaultTransferPort}',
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
                  final host = hostCtrl.text.trim();
                  final port =
                      int.tryParse(portCtrl.text.trim()) ??
                      LanDiscovery.defaultTransferPort;
                  if (host.isEmpty) {
                    notice(context, 'Enter the receiver’s IP address.');
                    return;
                  }
                  _sendFileTo(host, port);
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildApStatusBanner(BuildContext context) {
    if (_apStarting) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.xs),
        child: Row(
          children: [
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: Space.xs),
            Text(
              'Starting 5 GHz Wi-Fi Direct / AP…',
              style: context.mutedCaption,
            ),
          ],
        ),
      );
    }
    final info = _apInfo;
    if (info == null) return const SizedBox.shrink();
    if (info.active) {
      final modeLabel = info.mode == 'p2p'
          ? 'Wi-Fi Direct ${info.band ?? '5 GHz'}'
          : 'Temp AP';
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.xs),
        child: Row(
          children: [
            Icon(AppIcons.check, size: 16, color: context.tokens.mint),
            const SizedBox(width: Space.xs),
            Expanded(
              child: Text(
                '$modeLabel: ${info.ssid ?? 'Vaulty-Direct'}'
                '${info.password != null && info.password!.isNotEmpty ? ' · Pass: ${info.password}' : ''}',
                style: context.mutedCaption,
              ),
            ),
          ],
        ),
      );
    }
    if (info.errorCode == 'UNSUPPORTED') {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.xs),
        child: Text(
          'Desktop mode: share via same Wi-Fi, system hotspot, or USB.',
          style: context.mutedCaption,
        ),
      );
    }
    final settingsKind =
        info.errorCode == 'PERMISSION_DENIED' ? 'permissions' : 'hotspot';
    return AppCard(
      padding: const EdgeInsets.all(Space.sm + 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.warning, color: context.colors.error, size: 20),
          const SizedBox(width: Space.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  info.errorMessage ?? 'Temporary AP unavailable.',
                  style: context.type.bodySmall,
                ),
                const SizedBox(height: Space.xs),
                Wrap(
                  spacing: Space.xs,
                  children: [
                    TextButton(
                      onPressed: () => LocalApBridge.openSettings(settingsKind),
                      child: const Text('Open settings'),
                    ),
                    if (_activePairingToken == null)
                      TextButton(
                        onPressed: () => _startTempAp(force: true),
                        child: const Text('Retry'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHistorySection(BuildContext context) {
    if (_history.isEmpty) return const SizedBox.shrink();
    return AppCard(
      padding: const EdgeInsets.all(Space.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Text(
                  'Recent transfers',
                  style: context.type.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: _clearHistory,
                icon: Icon(
                  AppIcons.trash,
                  size: 16,
                  color: context.colors.error,
                ),
                label: Text(
                  'Clear',
                  style: TextStyle(color: context.colors.error),
                ),
              ),
            ],
          ),
          const SizedBox(height: Space.xs),
          for (final h in _history.take(8))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    h.direction == 'sent' ? AppIcons.share : AppIcons.download,
                    size: 16,
                    color: h.status == 'completed'
                        ? context.tokens.mint
                        : context.colors.error,
                  ),
                  const SizedBox(width: Space.xs),
                  Expanded(
                    child: Text(
                      h.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.type.bodyMedium,
                    ),
                  ),
                  const SizedBox(width: Space.xs),
                  Text(
                    '${bytesLabel(h.sizeBytes)} · '
                    '${h.status == 'completed' && h.durationMs > 0 ? '${(h.durationMs / 1000).toStringAsFixed(1)}s' : h.status}',
                    style: context.mutedCaption,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildProgressCard(BuildContext context, TransferSnapshot snap) {
    final isIndeterminate =
        snap.state == TransferState.scanning ||
        snap.state == TransferState.preparing ||
        snap.state == TransferState.waitingApproval ||
        snap.state == TransferState.reconstructing ||
        snap.state == TransferState.verifying;
    final remainingChunks =
        (snap.totalChunks - snap.completedChunks).clamp(0, snap.totalChunks);
    final showConnectedRipple = snap.pairingPin != null &&
        (snap.state == TransferState.waitingApproval ||
            snap.state == TransferState.transferring);

    return RepaintBoundary(
      child: AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showConnectedRipple) ...[
              _ConnectionRippleBanner(
                key: ValueKey('pin-${snap.pairingPin}'),
                label: 'Connected · PIN ${snap.pairingPin}',
                subtitle: 'End-to-end encrypted session established',
              ),
              const SizedBox(height: Space.sm),
            ],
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
            _PipelineStepper(
              stageIndex: snap.stageIndex,
              state: snap.state,
              stageTitle: snap.stageTitle,
              stageDetail: snap.stageDetail,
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
                'Saved: ${snap.outputPath}',
                style: context.mutedCaption,
              ),
            ],
            if (snap.pairingPin != null) ...[
              const SizedBox(height: Space.xs),
              Text(
                'Verify PIN ${snap.pairingPin}',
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
                        final me = _localDeviceName();
                        _activeSendEngine?.cancel(cancelledBy: me);
                        _activeReceiveEngine?.cancel(cancelledBy: me);
                      },
                    ),
                  ),
                ],
              ),
            ] else if (snap.state == TransferState.completed ||
                snap.state == TransferState.failed ||
                snap.state == TransferState.cancelled ||
                snap.state == TransferState.declined) ...[
              const SizedBox(height: Space.sm),
              Row(
                children: [
                  if (snap.state != TransferState.completed &&
                      _lastTarget != null &&
                      _mode == _ShareMode.send) ...[
                    Expanded(
                      child: AppButton(
                        label: 'Retry',
                        icon: AppIcons.refresh,
                        secondary: true,
                        onPressed: () {
                          final picked = _lastPickedFile;
                          if (picked != null) {
                            _startPickedFileTransfer(
                              _lastTarget!.$1,
                              _lastTarget!.$2,
                              picked.$1,
                              picked.$2,
                              picked.$3,
                              pairingToken: _lastPairingToken,
                            );
                          } else {
                            _sendFileTo(
                              _lastTarget!.$1,
                              _lastTarget!.$2,
                              pairingToken: _lastPairingToken,
                            );
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: Space.xs),
                  ],
                  Expanded(
                    child: AppButton(
                      label: 'Dismiss',
                      icon: AppIcons.close,
                      secondary: true,
                      onPressed: () {
                        ref.read(transferSnapshotProvider.notifier).state =
                            const TransferSnapshot();
                        setState(() {
                          _lastElapsed = null;
                          _lastPickedFile = null;
                          _lastPairingToken = null;
                        });
                      },
                    ),
                  ),
                ],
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

/// Compact AirDrop-style expanding concentric ripple shown once a peer connects.
class _ConnectionRippleBanner extends StatefulWidget {
  const _ConnectionRippleBanner({
    super.key,
    required this.label,
    required this.subtitle,
  });

  final String label;
  final String subtitle;

  @override
  State<_ConnectionRippleBanner> createState() =>
      _ConnectionRippleBannerState();
}

class _ConnectionRippleBannerState extends State<_ConnectionRippleBanner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  int _pulsesDone = 0;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          _pulsesDone++;
          if (_pulsesDone < 2 && mounted) {
            _ctrl.forward(from: 0);
          }
        }
      });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!MediaQuery.disableAnimationsOf(context) &&
        !_ctrl.isAnimating &&
        _pulsesDone == 0) {
      _ctrl.forward();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mint = context.tokens.mint;
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Space.sm + 2,
          vertical: Space.sm,
        ),
        decoration: BoxDecoration(
          color: mint.withValues(alpha: 0.14),
          borderRadius: Corners.card,
          border: Border.all(color: mint.withValues(alpha: 0.35)),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 44,
              height: 44,
              child: AnimatedBuilder(
                animation: _ctrl,
                builder: (_, _) => CustomPaint(
                  painter: _RipplePainter(
                    progress: _ctrl.value,
                    color: mint,
                  ),
                  child: Center(
                    child: Transform.scale(
                      scale: _ctrl.isAnimating
                          ? 0.92 +
                              0.08 *
                                  Curves.easeOutBack.transform(
                                    _ctrl.value.clamp(0.0, 1.0),
                                  )
                          : 1.0,
                      child: Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: mint,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          AppIcons.check,
                          size: 15,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.label,
                    style: context.type.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(widget.subtitle, style: context.mutedCaption),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RipplePainter extends CustomPainter {
  const _RipplePainter({required this.progress, required this.color});
  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = size.width / 2;
    for (final offset in const [0.0, 0.35]) {
      final t = (progress - offset).clamp(0.0, 1.0);
      if (t <= 0 || t >= 1.0) continue;
      final eased = Curves.easeOutCubic.transform(t);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0 * (1.0 - eased)
        ..color = color.withValues(alpha: (1.0 - eased) * 0.75);
      canvas.drawCircle(center, 12.0 + (maxR - 12.0) * eased, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _RipplePainter old) =>
      old.progress != progress || old.color != color;
}

/// 5-step transfer pipeline wizard showing active work & what happens next.
class _PipelineStepper extends StatelessWidget {
  const _PipelineStepper({
    required this.stageIndex,
    required this.state,
    this.stageTitle,
    this.stageDetail,
  });

  final int stageIndex;
  final TransferState state;
  final String? stageTitle;
  final String? stageDetail;

  static const _steps = ['Connect', 'Prepare', 'Approve', 'Stream', 'Verify'];

  String _nextHint(int idx) => switch (idx) {
        0 => 'Next: Chunk file & check delta/compression',
        1 => 'Next: Confirm pairing PIN on receiver',
        2 => 'Next: Stream encrypted chunks over Wi-Fi/USB',
        3 => 'Next: Reconstruct & verify checksum',
        4 => 'Next: Save verified file',
        _ => '',
      };

  @override
  Widget build(BuildContext context) {
    final mint = context.tokens.mint;
    final primary = context.colors.primary;
    final errorColor = context.colors.error;
    final isFailed = state == TransferState.failed ||
        state == TransferState.cancelled ||
        state == TransferState.declined;
    final isDone = state == TransferState.completed;
    final activeIdx = isDone ? _steps.length : stageIndex.clamp(0, _steps.length - 1);

    return Container(
      padding: const EdgeInsets.all(Space.sm),
      decoration: BoxDecoration(
        color: context.colors.surfaceContainer,
        borderRadius: Corners.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              for (var i = 0; i < _steps.length; i++) ...[
                Expanded(
                  child: Column(
                    children: [
                      Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: i < activeIdx
                              ? mint
                              : i == activeIdx
                              ? (isFailed ? errorColor : primary)
                              : context.colors.outlineVariant,
                        ),
                        child: Center(
                          child: i < activeIdx
                              ? const Icon(
                                  AppIcons.check,
                                  size: 13,
                                  color: Colors.white,
                                )
                              : i == activeIdx && isFailed
                              ? const Icon(
                                  AppIcons.close,
                                  size: 13,
                                  color: Colors.white,
                                )
                              : Text(
                                  '${i + 1}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        _steps[i],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.type.labelSmall?.copyWith(
                          fontWeight: i == activeIdx
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: i == activeIdx
                              ? context.colors.onSurface
                              : context.colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (i < _steps.length - 1)
                  Container(
                    width: 10,
                    height: 2,
                    margin: const EdgeInsets.only(bottom: 16),
                    color: i < activeIdx
                        ? mint
                        : context.colors.outlineVariant.withValues(alpha: 0.5),
                  ),
              ],
            ],
          ),
          if (stageTitle != null || stageDetail != null || !isDone && !isFailed) ...[
            const SizedBox(height: Space.xs),
            if (stageTitle != null)
              Text(
                stageTitle!,
                style: context.type.labelMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: isFailed ? errorColor : context.colors.onSurface,
                ),
              ),
            if (stageDetail != null)
              Text(stageDetail!, style: context.mutedCaption),
            if (!isDone && !isFailed && activeIdx < _steps.length)
              Text(
                _nextHint(activeIdx),
                style: context.type.labelSmall?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
          ],
        ],
      ),
    );
  }
}
