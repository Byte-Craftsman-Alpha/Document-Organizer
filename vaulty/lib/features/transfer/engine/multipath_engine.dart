import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart' show SimpleKeyPair;
import '../data/chunk_disk_io.dart';
import '../data/direct_share_ffi.dart';
import '../data/transfer_crypto.dart';
import '../data/usb_transport.dart';
import '../domain/safe_filename.dart';
import '../domain/transfer_framing.dart';
import '../domain/transfer_models.dart';
import 'dynamic_scheduler.dart';
import 'transfer_transport.dart';

/// Orchestrates encrypted/fast, crash-resumable, multi-path file transfers
/// across any set of active [TransferLink]s (Wi-Fi, USB, Internet, Bluetooth).
///
/// Supports:
/// - Dynamic attachment of parallel sockets on receiver via [attachReceiverLink]
///   (fixes multi-socket real Wi-Fi LAN transfers where sockets 2..N connect after socket 1!)
/// - Optional interactive receiver approval handshake (`approve` / `decline`)
/// - Clear sequential state transitions:
///   `preparing` -> `waitingApproval` -> `transferring` -> `reconstructing` -> `verifying` -> `completed`
class MultiPathEngine {
  MultiPathEngine({this.onSnapshot});

  final void Function(TransferSnapshot snapshot)? onSnapshot;
  final _links = <int, TransferLink>{};
  final _frameCounters = <int, int>{};
  final _subs = <int, StreamSubscription<TransferFrame>>{};
  Timer? _schedulerTimer;
  Timer? _pingTimer;
  bool _cancelled = false;
  bool _paused = false;
  String? _activePin;
  void Function(TransferLink link)? _receiverAttacher;
  final _pendingReceiverLinks = <TransferLink>[];
  Future<void> Function(FrameType type, [Uint8List? payload])? _controlSender;
  Future<void>? _pendingCancelFlush;
  String? _localName;
  String? _localRole;
  String? _cancelledBy;
  void Function()? _forceCancel;
  void Function()? _onPausedChanged;

  String? get pairingPin => _activePin;
  bool get isPaused => _paused;

  int _nextCounter(int linkId) {
    final next = (_frameCounters[linkId] ?? 0) + 1;
    _frameCounters[linkId] = next;
    return next;
  }

  /// Dynamically attaches a newly accepted socket (#2, #3, #4, USB, etc.) to
  /// an active [receiveFile] session so all parallel streams are processed!
  /// Queues links safely if they arrive before [receiveFile] finishes setup.
  void attachReceiverLink(TransferLink link) {
    final attacher = _receiverAttacher;
    if (attacher != null) {
      attacher(link);
    } else {
      _pendingReceiverLinks.add(link);
    }
  }

  /// Pauses active transfer and notifies the remote peer over the wire.
  Future<void> pause() async {
    if (_paused || _cancelled) return;
    _paused = true;
    _onPausedChanged?.call();
    try {
      await _controlSender?.call(FrameType.pause);
    } catch (_) {}
  }

  /// Resumes a paused transfer and notifies the remote peer over the wire.
  Future<void> resume() async {
    if (!_paused || _cancelled) return;
    _paused = false;
    _onPausedChanged?.call();
    try {
      await _controlSender?.call(FrameType.resume);
    } catch (_) {}
  }

  static String _formatCancelMessage({
    required bool localCancelled,
    String? cancelledBy,
    String? cancelledRole,
  }) {
    if (localCancelled) {
      return cancelledBy != null && cancelledBy.isNotEmpty
          ? 'Cancelled by you ($cancelledBy)'
          : 'Cancelled by you';
    }
    if (cancelledBy != null && cancelledBy.isNotEmpty) {
      return cancelledRole != null && cancelledRole.isNotEmpty
          ? 'Cancelled by $cancelledBy ($cancelledRole)'
          : 'Cancelled by $cancelledBy';
    }
    return 'Cancelled by remote device';
  }

  static (String? by, String? role) _parseCancelPayload(
    Uint8List plain, {
    required String fallbackRole,
  }) {
    if (plain.isEmpty) return (null, fallbackRole);
    try {
      final map = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
      final by = map['by'] is String ? (map['by'] as String).trim() : null;
      final role = map['role'] is String ? (map['role'] as String).trim() : fallbackRole;
      return ((by != null && by.isNotEmpty) ? by : null, role);
    } catch (_) {
      return (null, fallbackRole);
    }
  }

  /// Cancels active transfer immediately and broadcasts attribution to the remote peer.
  void cancel({String? cancelledBy}) {
    if (_cancelled) {
      _forceCancel?.call();
      return;
    }
    _cancelled = true;
    _paused = false;
    final actor = (cancelledBy != null && cancelledBy.trim().isNotEmpty)
        ? cancelledBy.trim()
        : (_localName ?? 'Remote peer');
    final role = _localRole ?? 'device';
    _cancelledBy = actor;
    _cleanupTimers();
    final send = _controlSender;
    if (send != null) {
      final payload = Uint8List.fromList(
        utf8.encode(jsonEncode({'by': actor, 'role': role})),
      );
      _pendingCancelFlush = send(FrameType.cancel, payload)
          .timeout(const Duration(milliseconds: 450))
          .catchError((Object _) {});
      unawaited(_pendingCancelFlush);
    }
    // Unblock all pending completers synchronously so cancel can never hang.
    _forceCancel?.call();
  }

  void _cleanupTimers() {
    _schedulerTimer?.cancel();
    _schedulerTimer = null;
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  /// Sends [file] across all supplied [links] using dynamic chunk scheduling,
  /// straggler racing (hedging), optional approval handshake, and stream hashing.
  Future<TransferSnapshot> sendFile({
    required File file,
    required List<TransferLink> links,
    TransferCrypto? crypto,
    bool enableEncryption = false,
    bool encryptChunks = true,
    bool autoCompress = false,
    int maxInFlightBytes = 16 * 1024 * 1024,
    bool fastHash = true,
    bool streamHash = true,
    bool waitForApproval = false,
    String? senderName,
    String? localName,
    double? estimatedMaxMbps,
    int? overrideChunkSize,
  }) async {
    if (links.isEmpty) {
      throw StateError('At least one active transfer link is required.');
    }
    _cancelled = false;
    _paused = false;
    _pendingCancelFlush = null;
    _localName = localName ?? senderName ?? 'Sender';
    _localRole = 'sender';
    _cancelledBy = null;
    String? remoteCancelledBy;
    String? remoteCancelledRole;
    var stageIndex = 0;
    var stageTitle = 'Connecting & securing…';
    var stageDetail = 'Opening parallel streams & X25519 key exchange';
    var sessionCrypto = crypto;
    _activePin = sessionCrypto?.pairingPin;
    SimpleKeyPair? localKeyPair;
    final handshakeDone = Completer<void>();
    if (sessionCrypto != null || !enableEncryption) {
      handshakeDone.complete();
    } else {
      localKeyPair = await TransferCrypto.generateKeyPair();
    }

    final displayFileName = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : file.path.split(Platform.pathSeparator).last;
    final fileLenHint = await file.length();
    stageIndex = 1;
    stageTitle = 'Chunking & preparing file…';
    stageDetail =
        'Splitting into ~${((fileLenHint + ((overrideChunkSize ?? 1024 * 1024) - 1)) ~/ (overrideChunkSize ?? 1024 * 1024))} chunks · Next: Peer handshake';
    onSnapshot?.call(
      TransferSnapshot(
        state: TransferState.preparing,
        fileName: displayFileName,
        totalBytes: fileLenHint,
        stageIndex: stageIndex,
        stageTitle: stageTitle,
        stageDetail: stageDetail,
      ),
    );

    final mediums = links.map((l) => l.medium.label).toSet().toList();
    final useStreamHash = streamHash && fastHash;
    final manifest = useStreamHash
        ? await ChunkDiskIO.buildStreamingManifest(
            file,
            overrideChunkSize: overrideChunkSize,
            senderName: senderName,
            estimatedMaxMbps: estimatedMaxMbps,
            mediums: mediums,
          )
        : await ChunkDiskIO.buildManifest(
            file,
            overrideChunkSize: overrideChunkSize,
            fastHash: fastHash,
          );

    final scheduler = DynamicScheduler(
      totalChunks: manifest.totalChunks,
      chunkLength: manifest.lengthOfChunk,
      maxInFlightBytes: maxInFlightBytes,
    );
    final rafByLink = <int, RandomAccessFile>{};
    final ioTailByLink = <int, Future<void>>{};
    Future<RandomAccessFile> handleFor(int linkId) async =>
        rafByLink[linkId] ??= await file.open(mode: FileMode.read);
    Future<T> serialRead<T>(int linkId, Future<T> Function() op) {
      final prev = ioTailByLink[linkId] ?? Future.value();
      final next = prev.then((_) => op());
      ioTailByLink[linkId] = next.then((_) {}, onError: (Object _) {});
      return next;
    }

    final approvalCompleter = Completer<bool>();
    if (!waitForApproval) approvalCompleter.complete(true);
    final completeAckCompleter = Completer<bool>();
    final completer = Completer<void>();
    var approved = !waitForApproval;
    var declined = false;
    var peerCancelled = false;
    var peerSupportsLz4 = false;
    var peerDpVersion = 0;
    var peerSupportsDelta = false;
    String? receivedDeltaSigB64;
    File? tempDeltaSigFile;
    File? tempDeltaPatchFile;
    var deltaActiveOnSender = false;
    final dpReadyCompleter = Completer<int?>();
    var dpSendHandle = 0;
    var dpAdbForwardPort = 0;
    var dpCompleted = false;
    var dpCompletedChunks = 0;
    var dpRetries = 0;
    var dpHedges = 0;
    var dartDataActive = false;
    String? fatalError;
    var lastProgressMs = DateTime.now().millisecondsSinceEpoch;
    var lastEmitMs = 0;
    final ackedSet = <int>{};
    final lastLinkActivityMs = <int, int>{};
    var exactAckedBytes = 0;
    final sendSpeedSw = Stopwatch();
    if (!waitForApproval) sendSpeedSw.start();
    var peakSendBps = 0.0;

    int ackedBytes() => exactAckedBytes.clamp(0, manifest.sizeBytes);

    double currentSendBps() {
      final sec = sendSpeedSw.elapsedMilliseconds / 1000.0;
      if (sec <= 0.05 || exactAckedBytes == 0) return 0;
      final bps = exactAckedBytes / sec;
      if (bps > peakSendBps) peakSendBps = bps;
      return bps;
    }

    void emit(TransferState state, {String? error, bool force = false}) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (!force &&
          state == TransferState.transferring &&
          nowMs - lastEmitMs < 40) {
        return;
      }
      lastEmitMs = nowMs;
      onSnapshot?.call(
        TransferSnapshot(
          state: state,
          fileName: manifest.fileName,
          totalBytes: manifest.sizeBytes,
          transferredBytes: ackedBytes(),
          completedChunks: dpCompleted
              ? (deltaActiveOnSender ? manifest.totalChunks : dpCompletedChunks)
              : (dpSendHandle != 0 ? dpCompletedChunks : scheduler.completedCount),
          totalChunks: manifest.totalChunks,
          aggregateSpeedBps: currentSendBps(),
          hedgedChunks: dpHedges + scheduler.hedgedCount,
          retriedChunks: dpRetries + scheduler.retriedCount,
          links: scheduler.metrics,
          pairingPin: sessionCrypto?.pairingPin,
          error: error,
          stageIndex: stageIndex,
          stageTitle: stageTitle,
          stageDetail: stageDetail,
          cancelledBy: state == TransferState.cancelled
              ? (_cancelled ? _cancelledBy : remoteCancelledBy)
              : null,
        ),
      );
    }

    Future<void> sendEncrypted(
      TransferLink link,
      FrameType type,
      Uint8List plaintext,
    ) async {
      final nonce = TransferCrypto.buildNonce(
        linkId: link.id,
        counter: _nextCounter(link.id),
        isSender: true,
      );
      final useRaw =
          type == FrameType.hello ||
          type == FrameType.pairOk ||
          sessionCrypto == null ||
          (!encryptChunks &&
              (type == FrameType.chunk ||
                  type == FrameType.compressedChunk ||
                  type == FrameType.ack ||
                  type == FrameType.nack));
      final payload = useRaw
          ? plaintext
          : await sessionCrypto!.seal(
              plaintext: plaintext,
              nonce: nonce,
              frameTypeCode: type.code,
            );
      await link.sendFrameParts(type: type, nonce: nonce, payload: payload);
    }

    Future<void> sendChunkParts(
      TransferLink link,
      FrameType type,
      Uint8List chunkHeader,
      Uint8List wireData,
    ) async {
      final nonce = TransferCrypto.buildNonce(
        linkId: link.id,
        counter: _nextCounter(link.id),
        isSender: true,
      );
      if (sessionCrypto == null || !encryptChunks) {
        await link.sendFrameParts(
          type: type,
          nonce: nonce,
          prefix: chunkHeader,
          payload: wireData,
        );
        return;
      }
      final sealed = await sessionCrypto!.sealParts(
        prefix: chunkHeader,
        body: wireData,
        nonce: nonce,
        frameTypeCode: type.code,
      );
      await link.sendFrameParts(type: type, nonce: nonce, payload: sealed);
    }

    _controlSender = (type, [payload]) async {
      final data = payload ?? Uint8List(0);
      final targets = _links.values.where((l) => l.isConnected).toList();
      if (type == FrameType.cancel) {
        await Future.wait(
          targets.map(
            (l) => sendEncrypted(l, type, data).catchError((Object _) {}),
          ),
        );
        return;
      }
      for (final l in targets) {
        try {
          await sendEncrypted(l, type, data);
          break;
        } catch (_) {}
      }
    };
    _forceCancel = () {
      if (dpSendHandle != 0) DirectShareFfi.instance.cancelDp(dpSendHandle);
      if (!handshakeDone.isCompleted) handshakeDone.complete();
      if (!dpReadyCompleter.isCompleted) dpReadyCompleter.complete(null);
      if (!approvalCompleter.isCompleted) approvalCompleter.complete(false);
      if (!completeAckCompleter.isCompleted) completeAckCompleter.complete(false);
      if (!completer.isCompleted) completer.complete();
      emit(
        TransferState.cancelled,
        error: _formatCancelMessage(
          localCancelled: true,
          cancelledBy: _localName,
        ),
        force: true,
      );
    };
    _onPausedChanged = () {
      if (dpSendHandle != 0) DirectShareFfi.instance.pauseDp(dpSendHandle, _paused);
      lastProgressMs = DateTime.now().millisecondsSinceEpoch;
      emit(_paused ? TransferState.paused : TransferState.transferring);
    };

    Future<void> pump() async {
      if (!dartDataActive ||
          dpSendHandle != 0 ||
          dpCompleted ||
          _cancelled ||
          !approved ||
          declined ||
          peerCancelled ||
          completer.isCompleted) {
        return;
      }
      if (_paused) {
        lastProgressMs = DateTime.now().millisecondsSinceEpoch;
        return;
      }
      final anyConnected = _links.values.any((l) => l.isConnected);
      if (!anyConnected) {
        fatalError = 'Connection lost (Wi-Fi dropped).';
        if (!completer.isCompleted) completer.complete();
        return;
      }
      final idleMs = DateTime.now().millisecondsSinceEpoch - lastProgressMs;
      if (idleMs > 20000) {
        fatalError = 'Transfer stalled — no response from receiver (20s).';
        if (!completer.isCompleted) completer.complete();
        return;
      }
      final dispatches = scheduler.pollDispatches();
      if (dispatches.isNotEmpty) {
        final liveMbps = currentSendBps() > 0
            ? currentSendBps() / (1024 * 1024)
            : (estimatedMaxMbps ?? 25.0);
        final shouldTryCompress =
            autoCompress &&
            ChunkDiskIO.isCompressible(
              manifest.fileName,
              estThroughputMbps: liveMbps,
            );
        // Dispatch every (chunk, link) concurrently — zero head-of-line blocking across links!
        await Future.wait(
          dispatches.map((d) async {
            final link = _links[d.linkId];
            if (link == null || !link.isConnected) {
              scheduler.markFailed(d.chunkIndex, d.linkId);
              return;
            }
            try {
              final data = await serialRead(d.linkId, () async {
                final handle = await handleFor(d.linkId);
                return ChunkDiskIO.readChunk(handle, manifest, d.chunkIndex);
              });
              final (wireData, compressed, hash16) =
                  ChunkDiskIO.hashAndMaybeCompress(
                    data,
                    tryCompress: shouldTryCompress,
                    peerSupportsLz4: peerSupportsLz4,
                    estThroughputMbps: liveMbps,
                  );
              final chunkHeader = useStreamHash
                  ? ChunkCodec.encodeStreamChunkHeader(
                      d.chunkIndex,
                      d.chunkIndex * manifest.chunkSize,
                      hash16,
                    )
                  : ChunkCodec.encodeChunkHeader(
                      d.chunkIndex,
                      d.chunkIndex * manifest.chunkSize,
                    );
              await sendChunkParts(
                link,
                compressed ? FrameType.compressedChunk : FrameType.chunk,
                chunkHeader,
                wireData,
              );
            } catch (_) {
              scheduler.markFailed(d.chunkIndex, d.linkId);
            }
          }),
        );
      }
      if (scheduler.isComplete && !completer.isCompleted) {
        completer.complete();
      } else {
        emit(TransferState.transferring);
      }
    }

    try {
      final seededSpeedBps =
          ((estimatedMaxMbps ?? 25.0) * 1024.0 * 1024.0 / links.length)
              .clamp(1024.0 * 1024.0, 250.0 * 1024.0 * 1024.0)
              .toDouble();
      for (final link in links) {
        _links[link.id] = link;
        scheduler.registerLink(
          LinkMetrics(
            linkId: link.id,
            medium: link.medium,
            speedBps: link.medium == TransferMedium.bluetooth
                ? 512.0 * 1024.0
                : link.medium == TransferMedium.usb
                ? (seededSpeedBps > 40.0 * 1024.0 * 1024.0
                    ? seededSpeedBps
                    : 40.0 * 1024.0 * 1024.0)
                : seededSpeedBps,
            rttMs: link.medium == TransferMedium.usb ? 3 : 16,
          ),
        );
        _subs[link.id] = link.frames.listen(
          (frame) async {
            try {
              if (frame.type == FrameType.pairOk && localKeyPair != null) {
                final remoteMap =
                    jsonDecode(utf8.decode(frame.payload)) as Map<String, dynamic>;
                final remoteCodecs =
                    (remoteMap['codecs'] as List<dynamic>?)
                        ?.map((e) => e.toString())
                        .toSet() ??
                    const <String>{};
                peerSupportsLz4 =
                    remoteCodecs.contains('lz4') && DirectShareFfi.instance.hasLz4;
                final remoteDp = remoteMap['dp'];
                peerDpVersion = (remoteDp is int && DirectShareFfi.instance.hasDataPlane)
                    ? remoteDp
                    : 0;
                peerSupportsDelta =
                    remoteMap['delta'] == true &&
                    DirectShareFfi.instance.hasFastCdcDelta &&
                    waitForApproval &&
                    useStreamHash &&
                    manifest.sizeBytes >= 4 * 1024 * 1024;
                final pubBytes = base64Decode(remoteMap['pub'] as String);
                sessionCrypto = await TransferCrypto.derive(
                  localPair: localKeyPair,
                  remotePublicKeyBytes: pubBytes,
                );
                _activePin = sessionCrypto!.pairingPin;
                if (!handshakeDone.isCompleted) handshakeDone.complete();
                return;
              }
              final plain = (frame.type == FrameType.chunk ||
                      frame.type == FrameType.compressedChunk ||
                      frame.type == FrameType.ack ||
                      frame.type == FrameType.nack) &&
                  !encryptChunks
                  ? frame.payload
                  : sessionCrypto == null
                  ? frame.payload
                  : await sessionCrypto!.open(
                      ciphertextWithTag: frame.payload,
                      nonce: frame.nonce,
                      frameTypeCode: frame.type.code,
                    );
              if (frame.type == FrameType.approve) {
                approved = true;
                if (peerSupportsDelta && plain.isNotEmpty) {
                  try {
                    final m = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
                    final b64 = m['deltaSigB64'];
                    if (b64 is String && b64.isNotEmpty) {
                      receivedDeltaSigB64 = b64;
                    }
                  } catch (_) {}
                }
                lastProgressMs = DateTime.now().millisecondsSinceEpoch;
                sendSpeedSw
                  ..reset()
                  ..start();
                if (!approvalCompleter.isCompleted) {
                  approvalCompleter.complete(true);
                }
                await pump();
              } else if (frame.type == FrameType.decline) {
                declined = true;
                if (!approvalCompleter.isCompleted) {
                  approvalCompleter.complete(false);
                }
                if (!completer.isCompleted) completer.complete();
              } else if (frame.type == FrameType.bitmask) {
                lastLinkActivityMs[link.id] = DateTime.now().millisecondsSinceEpoch;
                // Reconcile already-verified chunks from receiver checkpoint.
                final bm = ChunkBitmask.fromBase64(
                  manifest.totalChunks,
                  utf8.decode(plain),
                );
                for (var i = 0; i < manifest.totalChunks; i++) {
                  if (bm.get(i)) {
                    if (ackedSet.add(i)) {
                      exactAckedBytes += manifest.lengthOfChunk(i);
                    }
                    scheduler.markAcked(i, link.id);
                  }
                }
                lastProgressMs = DateTime.now().millisecondsSinceEpoch;
                await pump();
              } else if (frame.type == FrameType.dpReady) {
                try {
                  final dpMap =
                      jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
                  final p = dpMap['port'];
                  if (p is int && p > 0 && !dpReadyCompleter.isCompleted) {
                    dpReadyCompleter.complete(p);
                  }
                } catch (_) {
                  if (!dpReadyCompleter.isCompleted) {
                    dpReadyCompleter.complete(null);
                  }
                }
              } else if (frame.type == FrameType.pause) {
                _paused = true;
                if (dpSendHandle != 0) DirectShareFfi.instance.pauseDp(dpSendHandle, true);
                lastProgressMs = DateTime.now().millisecondsSinceEpoch;
                emit(TransferState.paused);
              } else if (frame.type == FrameType.resume) {
                _paused = false;
                if (dpSendHandle != 0) DirectShareFfi.instance.pauseDp(dpSendHandle, false);
                lastProgressMs = DateTime.now().millisecondsSinceEpoch;
                emit(TransferState.transferring);
                if (dpSendHandle == 0) await pump();
              } else if (frame.type == FrameType.cancel) {
                final (by, role) = _parseCancelPayload(
                  plain,
                  fallbackRole: 'receiver',
                );
                peerCancelled = true;
                remoteCancelledBy = by;
                remoteCancelledRole = role;
                if (dpSendHandle != 0) DirectShareFfi.instance.cancelDp(dpSendHandle);
                if (!dpReadyCompleter.isCompleted) dpReadyCompleter.complete(null);
                if (!approvalCompleter.isCompleted) {
                  approvalCompleter.complete(false);
                }
                if (!completer.isCompleted) completer.complete();
                emit(
                  TransferState.cancelled,
                  error: _formatCancelMessage(
                    localCancelled: false,
                    cancelledBy: remoteCancelledBy,
                    cancelledRole: remoteCancelledRole,
                  ),
                  force: true,
                );
              } else if (frame.type == FrameType.completeAck) {
                final (_, status) = ChunkCodec.decodeAck(plain);
                if (!completeAckCompleter.isCompleted) {
                  completeAckCompleter.complete(status == 0);
                }
              } else if (frame.type == FrameType.ack) {
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                lastLinkActivityMs[link.id] = nowMs;
                final (index, status) = ChunkCodec.decodeAck(plain);
                if (status == 0) {
                  lastProgressMs = nowMs;
                  if (ackedSet.add(index)) {
                    exactAckedBytes += manifest.lengthOfChunk(index);
                  }
                  scheduler.markAcked(index, link.id);
                } else {
                  scheduler.markFailed(index, link.id);
                }
                await pump();
              } else if (frame.type == FrameType.nack) {
                lastLinkActivityMs[link.id] = DateTime.now().millisecondsSinceEpoch;
                final (index, _) = ChunkCodec.decodeAck(plain);
                scheduler.markFailed(index, link.id);
                await pump();
              } else if (frame.type == FrameType.pong && plain.length >= 8) {
                lastLinkActivityMs[link.id] = DateTime.now().millisecondsSinceEpoch;
                final sentMs = ByteData.sublistView(plain).getInt64(0);
                final rtt =
                    (DateTime.now().millisecondsSinceEpoch - sentMs).toDouble();
                scheduler.recordPingRtt(link.id, rtt);
              }
            } catch (_) {
              scheduler.updateLinkState(link.id, LinkState.degraded);
            }
          },
          onError: (_) {
            scheduler.updateLinkState(link.id, LinkState.closed);
            pump();
          },
          onDone: () {
            scheduler.updateLinkState(link.id, LinkState.closed);
            pump();
          },
        );
      }

      // Perform ephemeral X25519 ECDH handshake before sending manifest.
      if (localKeyPair != null) {
        stageIndex = 0;
        stageTitle = 'Securing connection…';
        stageDetail = 'X25519 key exchange & SAS PIN generation';
        emit(TransferState.preparing, force: true);
        final pubBytes = await TransferCrypto.exportPublicKey(localKeyPair);
        final hello = utf8.encode(
          jsonEncode({
            'v': TransferFrame.version,
            'pub': base64Encode(pubBytes),
            'name': senderName ?? 'Vaulty Sender',
            'turbo': !encryptChunks,
            'dp': DirectShareFfi.instance.hasDataPlane
                ? (DirectShareFfi.instance.hasDpV3
                    ? 3
                    : (DirectShareFfi.instance.hasDpV2 ? 2 : 1))
                : 0,
            'delta': DirectShareFfi.instance.hasFastCdcDelta &&
                waitForApproval &&
                useStreamHash &&
                manifest.sizeBytes >= 4 * 1024 * 1024,
            'codecs': [
              'raw',
              'zlib',
              if (DirectShareFfi.instance.hasLz4) 'lz4',
            ],
          }),
        );
        await sendEncrypted(links.first, FrameType.hello, Uint8List.fromList(hello));
        await handshakeDone.future.timeout(
          const Duration(seconds: 10),
          onTimeout: () => throw StateError('Peer handshake timed out.'),
        );
      }

      // Exchange manifest on the primary active link (encrypted when sessionCrypto active).
      final manifestBytes = Uint8List.fromList(
        utf8.encode(jsonEncode(manifest.toJson())),
      );
      await sendEncrypted(links.first, FrameType.manifest, manifestBytes);

      if (waitForApproval) {
        stageIndex = 2;
        stageTitle = 'Waiting for approval…';
        stageDetail = 'Confirm pairing PIN on the receiver device';
        emit(TransferState.waitingApproval, force: true);
        final ok = await approvalCompleter.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => false,
        );
        if (!ok) {
          final snap = TransferSnapshot(
            state: (_cancelled || peerCancelled)
                ? TransferState.cancelled
                : declined
                ? TransferState.declined
                : TransferState.failed,
            fileName: manifest.fileName,
            totalBytes: manifest.sizeBytes,
            totalChunks: manifest.totalChunks,
            pairingPin: sessionCrypto?.pairingPin,
            stageIndex: 2,
            stageTitle: (_cancelled || peerCancelled)
                ? 'Cancelled'
                : declined
                ? 'Rejected by receiver'
                : 'Timed out',
            cancelledBy: _cancelled ? _cancelledBy : remoteCancelledBy,
            error: (_cancelled || peerCancelled)
                ? _formatCancelMessage(
                    localCancelled: _cancelled,
                    cancelledBy: _cancelled ? _localName : remoteCancelledBy,
                    cancelledRole: remoteCancelledRole,
                  )
                : declined
                ? 'Receiver declined the file transfer.'
                : 'Receiver did not respond in time.',
          );
          onSnapshot?.call(snap);
          return snap;
        }
      }

      stageIndex = 3;
      stageTitle = 'Preparing stream…';
      stageDetail = receivedDeltaSigB64 != null
          ? 'Comparing FastCDC delta against receiver file…'
          : '${mediums.join(' + ')} · ${encryptChunks ? 'AES-256-GCM encrypted' : 'Turbo raw'} · ${autoCompress ? 'Auto-compress' : 'Direct stream'}';
      emit(TransferState.transferring, force: true);

      // Fast path: zero-copy multi-threaded Rust TCP/file data plane (when both peers support it).
      final canUseDp =
          peerDpVersion >= 1 &&
          useStreamHash &&
          manifest.totalChunks > 0 &&
          sessionCrypto != null &&
          !links.any((l) => l.medium == TransferMedium.bluetooth);
      if (canUseDp) {
        var dpSrcPath = file.path;
        var dpFileSize = manifest.sizeBytes;
        var dpChunkSize = manifest.chunkSize;
        var dpTotalChunks = manifest.totalChunks;

        // If receiver sent a FastCDC signature for an existing same-named file, plan delta first!
        if (receivedDeltaSigB64 != null && DirectShareFfi.instance.hasFastCdcDelta) {
          stageIndex = 1;
          stageTitle = 'Planning FastCDC delta…';
          stageDetail = 'Finding unchanged blocks to skip re-sending';
          emit(TransferState.preparing, force: true);
          var sentPlan = false;
          try {
            final stamp = DateTime.now().microsecondsSinceEpoch;
            tempDeltaSigFile = File(
              '${Directory.systemTemp.path}${Platform.pathSeparator}vaulty_sig_$stamp.vcd1',
            );
            tempDeltaPatchFile = File(
              '${Directory.systemTemp.path}${Platform.pathSeparator}vaulty_patch_$stamp.vdpd',
            );
            await tempDeltaSigFile.writeAsBytes(
              base64Decode(receivedDeltaSigB64!),
              flush: true,
            );
            final stats = DirectShareFfi.instance.tryFastCdcPlanDelta(
              srcPath: file.path,
              baseSigPath: tempDeltaSigFile.path,
              outDeltaPath: tempDeltaPatchFile.path,
            );
            if (stats != null &&
                stats.patchBytes > 0 &&
                stats.patchBytes < (manifest.sizeBytes * 7) ~/ 10) {
              final srcBlake3 = DirectShareFfi.instance.tryBlake3FileHex(file.path);
              if (srcBlake3 != null) {
                dpSrcPath = tempDeltaPatchFile.path;
                dpFileSize = stats.patchBytes;
                dpChunkSize = manifest.chunkSize;
                dpTotalChunks =
                    (stats.patchBytes + dpChunkSize - 1) ~/ dpChunkSize;
                deltaActiveOnSender = true;
                await sendEncrypted(
                  links.first,
                  FrameType.deltaPlan,
                  Uint8List.fromList(
                    utf8.encode(
                      jsonEncode({
                        'use': true,
                        'patchSize': dpFileSize,
                        'chunkSize': dpChunkSize,
                        'totalChunks': dpTotalChunks,
                        'srcBlake3': srcBlake3,
                        'reusedPct': (stats.reusedFraction * 100.0),
                      }),
                    ),
                  ),
                );
                sentPlan = true;
              }
            }
          } catch (_) {}
          if (!sentPlan) {
            try {
              await sendEncrypted(
                links.first,
                FrameType.deltaPlan,
                Uint8List.fromList(utf8.encode(jsonEncode({'use': false}))),
              );
            } catch (_) {}
          }
        }

        final dpPort = await dpReadyCompleter.future.timeout(
          Duration(milliseconds: receivedDeltaSigB64 != null ? 5000 : 500),
          onTimeout: () => null,
        );
        if (dpPort != null && dpPort > 0 && !_cancelled && !peerCancelled) {
          final uniqueHosts = links
              .map((l) => l.remoteHost)
              .whereType<String>()
              .where((h) => h.isNotEmpty)
              .toSet()
              .toList();
          if (uniqueHosts.isEmpty) {
            uniqueHosts.add('127.0.0.1');
          }
          // Forward ephemeral dpPort over USB (`adb forward` for desktop -> phone)
          // so GUI USB transfers use the native Rust data plane too!
          if (uniqueHosts.contains(UsbTransportHelper.adbTunnelHost) &&
              !Platform.isAndroid &&
              !Platform.isIOS) {
            final ok = await UsbTransportHelper.ensureAdbForwardPort(dpPort);
            if (ok) dpAdbForwardPort = dpPort;
          }
          final hostCsv = uniqueHosts.join(',');
          // Measured optimum: 4 streams on single host (514 MB/s vs 321 MB/s at 8);
          // up to 6 streams when striping across multiple physical mediums (e.g. Wi-Fi + USB).
          final streamCount = uniqueHosts.length > 1
              ? (uniqueHosts.length * 3).clamp(4, 6)
              : 4;
          final perStreamInflight =
              (maxInFlightBytes ~/ (streamCount * dpChunkSize)).clamp(2, 6);
          final selectedMode = (!deltaActiveOnSender && autoCompress)
              ? DirectShareFfi.instance.selectCompressionMode(
                  fileName: manifest.fileName,
                  logicalCores: Platform.numberOfProcessors,
                  estThroughputMbps: estimatedMaxMbps ?? 25.0,
                )
              : 0;
          // Only select Deflate (mode 2) when peer supports dp v2; otherwise downgrade to LZ4 (mode 1).
          final codecMode =
              selectedMode == 2 && peerDpVersion < 2 ? 1 : selectedMode;
          // Enable XXH3-64 (bit 8 = 0x100) when peer supports dp v3 (zero wire bloat, ~5x faster).
          final compressMode =
              peerDpVersion >= 3 ? (codecMode | 0x100) : codecMode;
          Uint8List? initBm;
          if (!deltaActiveOnSender && ackedSet.isNotEmpty) {
            final bm = ChunkBitmask(dpTotalChunks);
            for (final idx in ackedSet) {
              bm.set(idx);
            }
            initBm = bm.toBytes();
          }
          final dpBufBytes =
              (!Platform.isAndroid || (estimatedMaxMbps ?? 0) >= 40.0)
              ? 4 * 1024 * 1024
              : 2 * 1024 * 1024;
          dpSendHandle = DirectShareFfi.instance.tryStartDpSender(
            srcPath: dpSrcPath,
            host: hostCsv,
            port: dpPort,
            fileSize: dpFileSize,
            chunkSize: dpChunkSize,
            totalChunks: dpTotalChunks,
            sessionKey: sessionCrypto!.sessionKeyBytes,
            encryptChunks: encryptChunks,
            compressMode: compressMode,
            initialBitmask: initBm,
            streamCount: streamCount,
            perStreamInflight: perStreamInflight,
            socketBufBytes: dpBufBytes,
          );
          if (dpSendHandle != 0) {
            final probe = DirectShareFfi.instance.pollDpStats(dpSendHandle);
            if (probe != null &&
                probe.state == DpStats.stateFailed &&
                probe.errorCode == 10) {
              // Receiver dpPort unreachable (e.g. firewall / unforwarded adb reverse) — fall back seamlessly.
              DirectShareFfi.instance.freeDp(dpSendHandle);
              dpSendHandle = 0;
            } else {
              stageIndex = 3;
              stageTitle = deltaActiveOnSender
                  ? 'Sending delta patch…'
                  : 'Streaming chunks…';
              final codecNote = deltaActiveOnSender
                  ? 'FastCDC + LZ4 patch'
                  : autoCompress
                  ? (codecMode == 2
                        ? 'Deflate slow-link codec'
                        : codecMode == 1
                        ? 'LZ4 auto-compress'
                        : 'Entropy-skipped raw')
                  : 'Direct raw';
              stageDetail =
                  '$codecNote · ${encryptChunks ? 'AES-256-GCM' : 'Turbo'} · ${peerDpVersion >= 3 ? 'XXH3-64' : 'fast-hash'} · ${uniqueHosts.length > 1 ? 'Wi-Fi + USB' : mediums.join(' + ')}';
              emit(TransferState.transferring, force: true);
            }
          }
        }
      }

      if (dpSendHandle != 0) {
        try {
          while (!_cancelled && !peerCancelled) {
            final st = DirectShareFfi.instance.pollDpStats(dpSendHandle);
            if (st == null) {
              fatalError = 'Rust data plane status unavailable.';
              break;
            }
            exactAckedBytes = st.bytesDone;
            dpCompletedChunks = st.chunksDone;
            dpRetries = st.retries;
            dpHedges = st.hedges;
            if (st.state == DpStats.stateCompleted) {
              dpCompleted = true;
              break;
            }
            if (st.state == DpStats.stateCancelled) {
              peerCancelled = true;
              break;
            }
            if (st.state == DpStats.stateFailed) {
              fatalError = 'Rust data plane failed (code ${st.errorCode}).';
              break;
            }
            emit(
              st.state == DpStats.statePaused
                  ? TransferState.paused
                  : TransferState.transferring,
            );
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        } finally {
          final h = dpSendHandle;
          dpSendHandle = 0;
          if (h != 0) DirectShareFfi.instance.freeDp(h);
        }
      } else {
        dartDataActive = true;
        final startActivityMs = DateTime.now().millisecondsSinceEpoch;
        for (final l in _links.values) {
          lastLinkActivityMs[l.id] = startActivityMs;
        }
        _schedulerTimer = Timer.periodic(
          const Duration(milliseconds: 200),
          (_) => pump(),
        );
        _pingTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final ts = Uint8List(8);
          ByteData.sublistView(ts).setInt64(0, nowMs);
          final healthyPeerExists = _links.values.any(
            (l) =>
                l.isConnected &&
                (nowMs - (lastLinkActivityMs[l.id] ?? startActivityMs)) < 2500,
          );
          var degradedAny = false;
          for (final l in _links.values) {
            if (!l.isConnected) continue;
            final silentMs = nowMs - (lastLinkActivityMs[l.id] ?? startActivityMs);
            if (healthyPeerExists && silentMs >= 4000) {
              scheduler.updateLinkState(l.id, LinkState.degraded);
              degradedAny = true;
              continue;
            }
            try {
              await sendEncrypted(l, FrameType.ping, ts);
            } catch (_) {
              scheduler.updateLinkState(l.id, LinkState.degraded);
              degradedAny = true;
            }
          }
          if (degradedAny) {
            unawaited(pump());
          }
        });

        await pump();
        await completer.future;
      }

      final sendDoneOk = dpCompleted || scheduler.isComplete;
      var finalAckOk = true;
      if (!_cancelled && !peerCancelled && !declined && sendDoneOk) {
        stageIndex = 4;
        stageTitle = deltaActiveOnSender
            ? 'Receiver applying delta & verifying…'
            : 'Verifying checksum on receiver…';
        stageDetail = deltaActiveOnSender
            ? 'Reconstructing file & checking BLAKE3 digest'
            : 'Confirming all chunks written intact';
        emit(TransferState.verifying, force: true);
        for (final l in _links.values) {
          if (l.isConnected) {
            try {
              await sendEncrypted(l, FrameType.done, Uint8List(0));
              break;
            } catch (_) {}
          }
        }
        if (manifest.totalChunks > 0) {
          finalAckOk = await completeAckCompleter.future.timeout(
            Duration(seconds: deltaActiveOnSender ? 90 : 15),
            onTimeout: () => true, // backward compatible with older receivers
          );
        }
      }

      final finalState = (_cancelled || peerCancelled)
          ? TransferState.cancelled
          : declined
          ? TransferState.declined
          : (fatalError != null || !sendDoneOk || !finalAckOk)
          ? TransferState.failed
          : TransferState.completed;
      final cancelMsg = finalState == TransferState.cancelled
          ? _formatCancelMessage(
              localCancelled: _cancelled,
              cancelledBy: _cancelled ? _localName : remoteCancelledBy,
              cancelledRole: remoteCancelledRole,
            )
          : null;
      final finalSnap = TransferSnapshot(
        state: finalState,
        fileName: manifest.fileName,
        totalBytes: manifest.sizeBytes,
        transferredBytes: finalState == TransferState.completed
            ? manifest.sizeBytes
            : ackedBytes(),
        completedChunks: dpCompleted
            ? (deltaActiveOnSender ? manifest.totalChunks : dpCompletedChunks)
            : scheduler.completedCount,
        totalChunks: manifest.totalChunks,
        aggregateSpeedBps: currentSendBps() > 0 ? currentSendBps() : peakSendBps,
        hedgedChunks: dpHedges + scheduler.hedgedCount,
        retriedChunks: dpRetries + scheduler.retriedCount,
        links: scheduler.metrics,
        pairingPin: sessionCrypto?.pairingPin,
        stageIndex: finalState == TransferState.completed ? 5 : stageIndex,
        stageTitle: finalState == TransferState.completed
            ? 'Verified & sent'
            : finalState == TransferState.cancelled
            ? cancelMsg
            : null,
        stageDetail: finalState == TransferState.completed
            ? (deltaActiveOnSender
                  ? 'FastCDC delta patch verified with BLAKE3'
                  : 'All chunks acknowledged & intact')
            : null,
        cancelledBy: finalState == TransferState.cancelled
            ? (_cancelled ? _cancelledBy : remoteCancelledBy)
            : null,
        error: fatalError ??
            cancelMsg ??
            (!finalAckOk ? 'Receiver integrity verification failed.' : null),
      );
      onSnapshot?.call(finalSnap);
      return finalSnap;
    } finally {
      final flush = _pendingCancelFlush;
      if (flush != null) {
        try {
          await flush.timeout(const Duration(milliseconds: 450));
        } catch (_) {}
      }
      _controlSender = null;
      _pendingCancelFlush = null;
      _forceCancel = null;
      _onPausedChanged = null;
      _cleanupTimers();
      for (final sub in _subs.values) {
        await sub.cancel();
      }
      _subs.clear();
      _links.clear();
      if (ioTailByLink.isNotEmpty) {
        await Future.wait(ioTailByLink.values);
        ioTailByLink.clear();
      }
      for (final h in rafByLink.values) {
        try {
          await h.close();
        } catch (_) {}
      }
      rafByLink.clear();
      if (dpAdbForwardPort != 0) {
        await UsbTransportHelper.removeAdbForwardPort(dpAdbForwardPort);
        dpAdbForwardPort = 0;
      }
      if (tempDeltaSigFile != null) {
        try {
          if (await tempDeltaSigFile.exists()) await tempDeltaSigFile.delete();
        } catch (_) {}
      }
      if (tempDeltaPatchFile != null) {
        try {
          if (await tempDeltaPatchFile.exists()) await tempDeltaPatchFile.delete();
        } catch (_) {}
      }
    }
  }

  /// Receives a file across all supplied (and dynamically attached) [links].
  /// If [onApprovalRequest] is provided, prompts the user before accepting chunks.
  Future<TransferSnapshot> receiveFile({
    required Directory outputDir,
    required List<TransferLink> links,
    TransferCrypto? crypto,
    bool enableEncryption = false,
    String? localName,
    Future<bool> Function(TransferManifest manifest)? onApprovalRequest,
  }) async {
    if (links.isEmpty) {
      throw StateError('At least one active transfer link is required.');
    }
    _cancelled = false;
    _paused = false;
    _pendingCancelFlush = null;
    _localName = localName ?? 'Receiver';
    _localRole = 'receiver';
    _cancelledBy = null;
    String? remoteCancelledBy;
    String? remoteCancelledRole;
    var recvStageIndex = 0;
    String? recvStageTitle = 'Connecting & securing…';
    String? recvStageDetail = 'Performing X25519 key exchange';
    var sessionCrypto = crypto;
    _activePin = sessionCrypto?.pairingPin;
    await outputDir.create(recursive: true);

    TransferManifest? manifest;
    ChunkBitmask? bitmask;
    RandomAccessFile? raf;
    File? outputFile;
    File? checkpointFile;
    final manifestReady = Completer<void>();
    final doneCompleter = Completer<void>();
    var declined = false;
    var peerCancelled = false;
    var turboMode = false;
    var peerSupportsDp = false;
    var peerSupportsDelta = false;
    File? pendingDeltaBase;
    File? tempDeltaPatchDest;
    var deltaActive = false;
    String? deltaExpectedBlake3;
    Completer<Map<String, dynamic>?>? deltaPlanCompleter;
    var dpRecvHandle = 0;
    Timer? dpPollTimer;
    var receivedBytes = 0;
    var lastWireBytes = 0;
    var lastRecvMs = DateTime.now().millisecondsSinceEpoch;
    var lastRecvEmitMs = 0;
    var checkpointPending = false;
    Future<void> checkpointTail = Future.value();
    String? recvError;
    final speedSw = Stopwatch()..start();
    var peakBps = 0.0;

    Future<void> ioTail = Future.value();
    Future<T> serialIo<T>(Future<T> Function() op) {
      final next = ioTail.then((_) => op());
      ioTail = next.then((_) {}, onError: (Object _) {});
      return next;
    }

    double currentBps() {
      final sec = speedSw.elapsedMilliseconds / 1000.0;
      if (sec <= 0.01) return 0;
      final bps = receivedBytes / sec;
      if (bps > peakBps) peakBps = bps;
      return bps;
    }

    void emit(TransferState state, {String? error, bool force = false}) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (!force &&
          state == TransferState.transferring &&
          nowMs - lastRecvEmitMs < 40) {
        return;
      }
      lastRecvEmitMs = nowMs;
      final m = manifest;
      final b = bitmask;
      onSnapshot?.call(
        TransferSnapshot(
          state: state,
          fileName: m?.fileName,
          totalBytes: m?.sizeBytes ?? 0,
          transferredBytes: receivedBytes.clamp(0, m?.sizeBytes ?? 0),
          completedChunks: b?.completedCount ?? 0,
          totalChunks: m?.totalChunks ?? 0,
          aggregateSpeedBps: currentBps(),
          links: _links.values
              .map((l) => LinkMetrics(linkId: l.id, medium: l.medium))
              .toList(),
          pairingPin: sessionCrypto?.pairingPin,
          error: error,
          outputPath: outputFile?.path,
          stageIndex: recvStageIndex,
          stageTitle: recvStageTitle,
          stageDetail: recvStageDetail,
          cancelledBy: state == TransferState.cancelled
              ? (_cancelled ? _cancelledBy : remoteCancelledBy)
              : null,
        ),
      );
    }

    Future<void> sendEncrypted(
      TransferLink link,
      FrameType type,
      Uint8List plaintext,
    ) async {
      final nonce = TransferCrypto.buildNonce(
        linkId: link.id,
        counter: _nextCounter(link.id),
        isSender: false,
      );
      final useRaw =
          type == FrameType.hello ||
          type == FrameType.pairOk ||
          sessionCrypto == null ||
          (turboMode &&
              (type == FrameType.chunk ||
                  type == FrameType.compressedChunk ||
                  type == FrameType.ack ||
                  type == FrameType.nack));
      final payload = useRaw
          ? plaintext
          : await sessionCrypto!.seal(
              plaintext: plaintext,
              nonce: nonce,
              frameTypeCode: type.code,
            );
      await link.sendFrameParts(type: type, nonce: nonce, payload: payload);
    }

    _controlSender = (type, [payload]) async {
      final data = payload ?? Uint8List(0);
      final targets = _links.values.where((l) => l.isConnected).toList();
      if (type == FrameType.cancel) {
        await Future.wait(
          targets.map(
            (l) => sendEncrypted(l, type, data).catchError((Object _) {}),
          ),
        );
        return;
      }
      for (final l in targets) {
        try {
          await sendEncrypted(l, type, data);
          break;
        } catch (_) {}
      }
    };
    _forceCancel = () {
      if (dpRecvHandle != 0) DirectShareFfi.instance.cancelDp(dpRecvHandle);
      if (!manifestReady.isCompleted) manifestReady.complete();
      if (!doneCompleter.isCompleted) doneCompleter.complete();
      emit(
        TransferState.cancelled,
        error: _formatCancelMessage(
          localCancelled: true,
          cancelledBy: _localName,
        ),
        force: true,
      );
    };
    _onPausedChanged = () {
      if (dpRecvHandle != 0) DirectShareFfi.instance.pauseDp(dpRecvHandle, _paused);
      lastRecvMs = DateTime.now().millisecondsSinceEpoch;
      emit(_paused ? TransferState.paused : TransferState.transferring);
    };

    void subscribeLink(TransferLink link) {
      if (_links.containsKey(link.id)) return;
      _links[link.id] = link;
      _subs[link.id] = link.frames.listen((frame) async {
        try {
          if (frame.type == FrameType.hello) {
            final helloMap =
                jsonDecode(utf8.decode(frame.payload)) as Map<String, dynamic>;
            final remotePub = base64Decode(helloMap['pub'] as String);
            turboMode = helloMap['turbo'] == true;
            final remoteDp = helloMap['dp'];
            peerSupportsDp =
                remoteDp is int && remoteDp >= 1 && DirectShareFfi.instance.hasDataPlane;
            peerSupportsDelta =
                helloMap['delta'] == true &&
                DirectShareFfi.instance.hasFastCdcDelta &&
                DirectShareFfi.instance.hasDataPlane;
            final kp = await TransferCrypto.generateKeyPair();
            sessionCrypto = await TransferCrypto.derive(
              localPair: kp,
              remotePublicKeyBytes: remotePub,
            );
            _activePin = sessionCrypto!.pairingPin;
            final localPub = await TransferCrypto.exportPublicKey(kp);
            await sendEncrypted(
              link,
              FrameType.pairOk,
              Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'v': TransferFrame.version,
                    'pub': base64Encode(localPub),
                    'dp': DirectShareFfi.instance.hasDataPlane
                        ? (DirectShareFfi.instance.hasDpV3
                            ? 3
                            : (DirectShareFfi.instance.hasDpV2 ? 2 : 1))
                        : 0,
                    'delta': DirectShareFfi.instance.hasFastCdcDelta,
                    'codecs': [
                      'raw',
                      'zlib',
                      if (DirectShareFfi.instance.hasLz4) 'lz4',
                    ],
                  }),
                ),
              ),
            );
            return;
          }
          final plain = (turboMode &&
                  (frame.type == FrameType.chunk ||
                      frame.type == FrameType.compressedChunk ||
                      frame.type == FrameType.ack ||
                      frame.type == FrameType.nack)) ||
              sessionCrypto == null
              ? frame.payload
              : await sessionCrypto!.open(
                  ciphertextWithTag: frame.payload,
                  nonce: frame.nonce,
                  frameTypeCode: frame.type.code,
                );
          // Reset stall watchdog on ANY received frame after approval.
          if (manifestReady.isCompleted) {
            lastRecvMs = DateTime.now().millisecondsSinceEpoch;
          }
          if (frame.type == FrameType.pause) {
            _paused = true;
            if (dpRecvHandle != 0) DirectShareFfi.instance.pauseDp(dpRecvHandle, true);
            emit(TransferState.paused);
            return;
          } else if (frame.type == FrameType.resume) {
            _paused = false;
            if (dpRecvHandle != 0) DirectShareFfi.instance.pauseDp(dpRecvHandle, false);
            lastRecvMs = DateTime.now().millisecondsSinceEpoch;
            emit(TransferState.transferring);
            return;
          } else if (frame.type == FrameType.deltaPlan) {
            final c = deltaPlanCompleter;
            if (c != null && !c.isCompleted) {
              try {
                c.complete(
                  jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
                );
              } catch (_) {
                c.complete(null);
              }
            }
            return;
          } else if (frame.type == FrameType.cancel) {
            final (by, role) = _parseCancelPayload(
              plain,
              fallbackRole: 'sender',
            );
            peerCancelled = true;
            remoteCancelledBy = by;
            remoteCancelledRole = role;
            if (dpRecvHandle != 0) DirectShareFfi.instance.cancelDp(dpRecvHandle);
            if (deltaPlanCompleter != null && !deltaPlanCompleter!.isCompleted) {
              deltaPlanCompleter!.complete(null);
            }
            if (!manifestReady.isCompleted) manifestReady.complete();
            if (!doneCompleter.isCompleted) doneCompleter.complete();
            emit(
              TransferState.cancelled,
              error: _formatCancelMessage(
                localCancelled: false,
                cancelledBy: remoteCancelledBy,
                cancelledRole: remoteCancelledRole,
              ),
              force: true,
            );
            return;
          }
          if (frame.type == FrameType.manifest) {
            if (!manifestReady.isCompleted) {
              final incoming = TransferManifest.fromJson(
                jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
              );
              manifest = incoming;

              final safeCandidate = File(
                '${outputDir.path}${Platform.pathSeparator}${SafeFilename.sanitize(incoming.fileName)}',
              );
              final resumeCheckpoint = File('${safeCandidate.path}.vaulty-xfer');
              final restored = await ChunkDiskIO.loadCheckpoint(resumeCheckpoint);

              if (onApprovalRequest != null) {
                recvStageIndex = 2;
                recvStageTitle = 'Waiting for your approval…';
                recvStageDetail = 'Review file details & confirm PIN';
                emit(TransferState.waitingApproval, force: true);
                final accepted = await onApprovalRequest(incoming);
                if (_cancelled || peerCancelled) {
                  if (!manifestReady.isCompleted) manifestReady.complete();
                  if (!doneCompleter.isCompleted) doneCompleter.complete();
                  return;
                }
                if (!accepted) {
                  declined = true;
                  await sendEncrypted(link, FrameType.decline, Uint8List(0));
                  manifestReady.complete();
                  if (!doneCompleter.isCompleted) doneCompleter.complete();
                  return;
                }
              }

              // Adaptive FastCDC gating: skip 128 MB+ eMMC signature scan on Android when
              // already running over fast USB (>=30 MB/s), keeping delta enabled for Wi-Fi/hotspot!
              final allUsbLinks = _links.values.isNotEmpty &&
                  _links.values.every((l) => l.medium == TransferMedium.usb);
              final skipDeltaForFastAndroidUsb =
                  Platform.isAndroid &&
                  allUsbLinks &&
                  incoming.sizeBytes >= 128 * 1024 * 1024;
              // Check if we can offer a FastCDC delta signature for an existing same-named file.
              // Computed only after user accepts so the approval dialog pops up instantaneously!
              String? offeredDeltaSigB64;
              if (restored == null &&
                  !skipDeltaForFastAndroidUsb &&
                  peerSupportsDelta &&
                  peerSupportsDp &&
                  incoming.wholeFileSha256 == 'stream:fast' &&
                  incoming.sizeBytes >= 4 * 1024 * 1024 &&
                  await safeCandidate.exists() &&
                  await safeCandidate.length() >= 1024 * 1024) {
                recvStageIndex = 1;
                recvStageTitle = 'Checking existing file for delta…';
                recvStageDetail = 'Building FastCDC signature to skip unchanged blocks';
                emit(TransferState.preparing, force: true);
                final sigFile = File(
                  '${outputDir.path}${Platform.pathSeparator}.vaulty_sig_${DateTime.now().microsecondsSinceEpoch}.vcd1',
                );
                try {
                  final avgSz = incoming.sizeBytes >= 16 * 1024 * 1024
                      ? 256 * 1024
                      : 128 * 1024;
                  final cnt = DirectShareFfi.instance.tryFastCdcSignature(
                    basePath: safeCandidate.path,
                    outSigPath: sigFile.path,
                    avgChunkSize: avgSz,
                  );
                  if (cnt != null && cnt > 0 && await sigFile.length() <= 1024 * 1024) {
                    offeredDeltaSigB64 = base64Encode(await sigFile.readAsBytes());
                    pendingDeltaBase = safeCandidate;
                    deltaPlanCompleter = Completer<Map<String, dynamic>?>();
                  }
                } catch (_) {} finally {
                  try {
                    if (await sigFile.exists()) await sigFile.delete();
                  } catch (_) {}
                }
              }

              if (onApprovalRequest != null || offeredDeltaSigB64 != null) {
                await sendEncrypted(
                  link,
                  FrameType.approve,
                  offeredDeltaSigB64 != null
                      ? Uint8List.fromList(
                          utf8.encode(jsonEncode({'deltaSigB64': offeredDeltaSigB64})),
                        )
                      : Uint8List(0),
                );
              }

              // Check for a resumable checkpoint matching this file's name/size/chunkSize.
              if (restored != null &&
                  restored.$1.fileName == incoming.fileName &&
                  restored.$1.sizeBytes == incoming.sizeBytes &&
                  restored.$1.chunkSize == incoming.chunkSize) {
                outputFile = safeCandidate;
                checkpointFile = resumeCheckpoint;
                bitmask = restored.$2;
                // Send BITMASK back so sender skips already-verified chunks!
                if (bitmask!.completedCount > 0) {
                  await sendEncrypted(
                    link,
                    FrameType.bitmask,
                    Uint8List.fromList(utf8.encode(bitmask!.toBase64())),
                  );
                }
              } else {
                outputFile = await SafeFilename.uniqueFile(
                  outputDir,
                  incoming.fileName,
                );
                checkpointFile = File('${outputFile!.path}.vaulty-xfer');
                bitmask = ChunkBitmask(incoming.totalChunks);
              }

              var dpDestPath = outputFile!.path;
              var dpSizeBytes = incoming.sizeBytes;
              var dpChunkSize = incoming.chunkSize;
              var dpTotalChunks = incoming.totalChunks;
              if (offeredDeltaSigB64 != null && deltaPlanCompleter != null) {
                final plan = await deltaPlanCompleter!.future.timeout(
                  const Duration(seconds: 20),
                  onTimeout: () => null,
                );
                if (plan != null &&
                    plan['use'] == true &&
                    plan['patchSize'] is int &&
                    plan['chunkSize'] is int &&
                    plan['totalChunks'] is int &&
                    plan['srcBlake3'] is String) {
                  deltaActive = true;
                  deltaExpectedBlake3 = plan['srcBlake3'] as String;
                  dpSizeBytes = plan['patchSize'] as int;
                  dpChunkSize = plan['chunkSize'] as int;
                  dpTotalChunks = plan['totalChunks'] as int;
                  tempDeltaPatchDest = File('${outputFile!.path}.vaulty-delta.tmp');
                  dpDestPath = tempDeltaPatchDest!.path;
                  bitmask = ChunkBitmask(dpTotalChunks);
                }
              }

              // Fast path: start zero-copy multi-threaded Rust data-plane receiver for stream:fast transfers.
              final canUseDp =
                  peerSupportsDp &&
                  incoming.wholeFileSha256 == 'stream:fast' &&
                  dpTotalChunks > 0 &&
                  sessionCrypto != null;
              if (canUseDp) {
                final dpRecvBufBytes =
                    (!Platform.isAndroid || (incoming.estimatedMaxMbps ?? 0) >= 40.0)
                    ? 4 * 1024 * 1024
                    : 2 * 1024 * 1024;
                final dpRes = DirectShareFfi.instance.tryStartDpReceiver(
                  destPath: dpDestPath,
                  fileSize: dpSizeBytes,
                  chunkSize: dpChunkSize,
                  totalChunks: dpTotalChunks,
                  sessionKey: sessionCrypto!.sessionKeyBytes,
                  encryptChunks: !turboMode,
                  initialBitmask: (!deltaActive && bitmask!.completedCount > 0)
                      ? bitmask!.toBytes()
                      : null,
                  socketBufBytes: dpRecvBufBytes,
                );
                if (dpRes != null) {
                  dpRecvHandle = dpRes.$1;
                  final dpPort = dpRes.$2;
                  await sendEncrypted(
                    link,
                    FrameType.dpReady,
                    Uint8List.fromList(
                      utf8.encode(jsonEncode({'port': dpPort, 'streams': 4})),
                    ),
                  );
                  dpPollTimer = Timer.periodic(
                    const Duration(milliseconds: 12),
                    (_) {
                      if (dpRecvHandle == 0 || doneCompleter.isCompleted) return;
                      final st = DirectShareFfi.instance.pollDpStats(dpRecvHandle);
                      if (st == null) return;
                      if (st.bytesDone > receivedBytes || st.wireBytes > lastWireBytes) {
                        receivedBytes = st.bytesDone;
                        lastWireBytes = st.wireBytes;
                        lastRecvMs = DateTime.now().millisecondsSinceEpoch;
                      }
                      if (st.state == DpStats.stateCompleted) {
                        final bmBytes = DirectShareFfi.instance.copyDpBitmask(
                          dpRecvHandle,
                          dpTotalChunks,
                        );
                        if (bmBytes != null) {
                          bitmask = ChunkBitmask.fromBytes(
                            dpTotalChunks,
                            bmBytes,
                          );
                        }
                        if (!doneCompleter.isCompleted) doneCompleter.complete();
                      } else if (st.state == DpStats.stateCancelled) {
                        peerCancelled = true;
                        if (!doneCompleter.isCompleted) doneCompleter.complete();
                      } else if (st.state == DpStats.stateFailed) {
                        recvError = 'Rust data plane receive error (${st.errorCode}).';
                        if (!doneCompleter.isCompleted) doneCompleter.complete();
                      } else {
                        emit(
                          st.state == DpStats.statePaused
                              ? TransferState.paused
                              : TransferState.transferring,
                        );
                      }
                    },
                  );
                }
              }

              if (dpRecvHandle == 0) {
                raf = await outputFile!.open(mode: FileMode.writeOnlyAppend);
                await raf!.truncate(incoming.sizeBytes);
              }
              lastRecvMs = DateTime.now().millisecondsSinceEpoch;
              speedSw.reset();
              speedSw.start();
              manifestReady.complete();
              if (incoming.totalChunks == 0) {
                emit(TransferState.completed);
                if (!doneCompleter.isCompleted) doneCompleter.complete();
              } else {
                recvStageIndex = 3;
                recvStageTitle = deltaActive
                    ? 'Receiving delta patch…'
                    : 'Receiving chunks…';
                recvStageDetail =
                    '${turboMode ? 'Turbo raw' : 'AES-256-GCM'} · ${peerSupportsDp ? 'Rust Data Plane' : 'Dart streams'}';
                emit(TransferState.transferring, force: true);
              }
            }
          } else if (frame.type == FrameType.chunk ||
              frame.type == FrameType.compressedChunk) {
            await manifestReady.future;
            if (declined || manifest == null || bitmask == null) {
              return;
            }
            // Sender fell back from Rust dpPort to Dart control links — switch seamlessly!
            if (raf == null && dpRecvHandle != 0) {
              dpPollTimer?.cancel();
              dpPollTimer = null;
              final h = dpRecvHandle;
              dpRecvHandle = 0;
              final bmBytes = DirectShareFfi.instance.copyDpBitmask(
                h,
                manifest!.totalChunks,
              );
              if (bmBytes != null) {
                bitmask = ChunkBitmask.fromBytes(manifest!.totalChunks, bmBytes);
              }
              DirectShareFfi.instance.cancelDp(h);
              DirectShareFfi.instance.freeDp(h);
              raf = await outputFile!.open(mode: FileMode.writeOnlyAppend);
              await raf!.truncate(manifest!.sizeBytes);
            }
            if (raf == null) return;
            final isStreamHash = manifest!.wholeFileSha256 == 'stream:fast';
            final isCompressed = frame.type == FrameType.compressedChunk;
            final int index;
            final int offset;
            final String expectedHash;
            final Uint8List rawWire;
            if (isStreamHash) {
              final decoded = ChunkCodec.decodeChunkWithHash(plain);
              index = decoded.$1;
              offset = decoded.$2;
              expectedHash = decoded.$3;
              rawWire = decoded.$4;
            } else {
              final decoded = ChunkCodec.decodeChunk(plain);
              index = decoded.$1;
              offset = decoded.$2;
              rawWire = decoded.$3;
              expectedHash =
                  (index >= 0 && index < manifest!.chunkHashes.length)
                      ? manifest!.chunkHashes[index]
                      : '';
            }
            final needFastHash = isStreamHash || expectedHash.length == 16;
            late final Uint8List data;
            late final String actualHash;
            if (needFastHash) {
              final res = ChunkDiskIO.decompressAndHash(
                rawWire,
                isCompressed: isCompressed,
                needFastHash: true,
              );
              data = res.$1;
              actualHash = res.$2;
            } else {
              data = isCompressed ? ChunkDiskIO.decompress(rawWire) : rawWire;
              actualHash = await ChunkDiskIO.sha256HexAsync(data);
            }
            if (index < 0 || index >= manifest!.totalChunks) {
              await sendEncrypted(
                link,
                FrameType.nack,
                ChunkCodec.encodeAck(index, status: 1),
              );
              return;
            }
            if (bitmask!.get(index)) {
              await sendEncrypted(
                link,
                FrameType.ack,
                ChunkCodec.encodeAck(index, status: 0),
              );
              return;
            }
            if (actualHash != expectedHash) {
              await sendEncrypted(
                link,
                FrameType.nack,
                ChunkCodec.encodeAck(index, status: 1),
              );
              return;
            }
            var wroteNow = false;
            await serialIo(() async {
              if (raf == null || _cancelled || peerCancelled || recvError != null) {
                return;
              }
              if (bitmask!.get(index)) return;
              await ChunkDiskIO.writeChunk(raf!, offset, data);
              bitmask!.set(index);
              receivedBytes += data.length;
              wroteNow = true;
            });
            if (_cancelled || peerCancelled || recvError != null || raf == null) {
              return;
            }
            if (wroteNow) {
              lastRecvMs = DateTime.now().millisecondsSinceEpoch;
            }
            // Send ACK immediately after validated write — persist checkpoint off the ACK critical path!
            await sendEncrypted(
              link,
              FrameType.ack,
              ChunkCodec.encodeAck(index, status: 0),
            );
            // Skip checkpoint fsync on final chunk — done handler verifies & deletes it immediately.
            if (!checkpointPending &&
                !bitmask!.isComplete &&
                bitmask!.completedCount % 32 == 0) {
              checkpointPending = true;
              final mSnap = manifest!;
              final bSnap = ChunkBitmask.fromBytes(
                bitmask!.totalChunks,
                bitmask!.toBytes(),
              );
              checkpointTail = checkpointTail.then((_) async {
                try {
                  await ChunkDiskIO.saveCheckpoint(checkpointFile!, mSnap, bSnap);
                } catch (_) {} finally {
                  checkpointPending = false;
                }
              });
            }
            emit(TransferState.transferring);
            if (bitmask!.isComplete && !doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          } else if (frame.type == FrameType.ping) {
            await sendEncrypted(link, FrameType.pong, plain);
          } else if (frame.type == FrameType.done &&
              bitmask != null &&
              bitmask!.isComplete &&
              !doneCompleter.isCompleted) {
            doneCompleter.complete();
          }
        } catch (_) {
          // Keep link listening unless all links close.
        }
      }, onDone: () {
        if (!_links.values.any((l) => l.isConnected) &&
            !doneCompleter.isCompleted &&
            (bitmask == null || !bitmask!.isComplete)) {
          recvError = 'Sender disconnected.';
          if (!manifestReady.isCompleted) manifestReady.complete();
          doneCompleter.complete();
        }
      }, onError: (_) {
        if (!_links.values.any((l) => l.isConnected) &&
            !doneCompleter.isCompleted &&
            (bitmask == null || !bitmask!.isComplete)) {
          recvError = 'Connection lost.';
          if (!manifestReady.isCompleted) manifestReady.complete();
          doneCompleter.complete();
        }
      });
    }

    _receiverAttacher = subscribeLink;
    Timer? stallTimer;
    try {
      for (final link in links) {
        subscribeLink(link);
      }
      if (_pendingReceiverLinks.isNotEmpty) {
        final queued = List<TransferLink>.from(_pendingReceiverLinks);
        _pendingReceiverLinks.clear();
        for (final link in queued) {
          subscribeLink(link);
        }
      }

      // Watchdog: abort cleanly if Wi-Fi drops or transfer stalls for >20s (frozen while paused).
      stallTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (doneCompleter.isCompleted || !manifestReady.isCompleted) return;
        if (declined || _paused || peerCancelled || _cancelled || bitmask == null) {
          lastRecvMs = DateTime.now().millisecondsSinceEpoch;
          return;
        }
        final idleMs = DateTime.now().millisecondsSinceEpoch - lastRecvMs;
        if (idleMs > 20000 && !bitmask!.isComplete) {
          recvError = 'Connection lost — no data received for 20s (check Wi-Fi).';
          doneCompleter.complete();
        }
      });

      await doneCompleter.future;
      stallTimer.cancel();

      Future<void> closeRafSafely({required bool flush}) async {
        for (final sub in _subs.values) {
          await sub.cancel();
        }
        _subs.clear();
        await ioTail;
        final h = raf;
        raf = null;
        if (h != null) {
          if (flush) {
            try {
              await h.flush();
            } catch (_) {}
          }
          try {
            await h.close();
          } catch (_) {}
        }
      }

      if (_cancelled || peerCancelled) {
        await closeRafSafely(flush: true);
        final cancelMsg = _formatCancelMessage(
          localCancelled: _cancelled,
          cancelledBy: _cancelled ? _localName : remoteCancelledBy,
          cancelledRole: remoteCancelledRole,
        );
        final snap = TransferSnapshot(
          state: TransferState.cancelled,
          fileName: manifest?.fileName,
          totalBytes: manifest?.sizeBytes ?? 0,
          transferredBytes: (manifest == null || bitmask == null)
              ? 0
              : (bitmask!.completedCount * manifest!.chunkSize).clamp(
                  0,
                  manifest!.sizeBytes,
                ),
          completedChunks: bitmask?.completedCount ?? 0,
          totalChunks: manifest?.totalChunks ?? 0,
          pairingPin: sessionCrypto?.pairingPin,
          stageIndex: recvStageIndex,
          stageTitle: cancelMsg,
          cancelledBy: _cancelled ? _cancelledBy : remoteCancelledBy,
          error: cancelMsg,
        );
        onSnapshot?.call(snap);
        return snap;
      }
      if (declined) {
        final snap = TransferSnapshot(
          state: TransferState.declined,
          fileName: manifest?.fileName,
          totalBytes: manifest?.sizeBytes ?? 0,
          totalChunks: manifest?.totalChunks ?? 0,
          error: 'Transfer declined.',
        );
        onSnapshot?.call(snap);
        return snap;
      }
      if (recvError != null) {
        await closeRafSafely(flush: true);
        final snap = TransferSnapshot(
          state: TransferState.failed,
          fileName: manifest?.fileName,
          totalBytes: manifest?.sizeBytes ?? 0,
          transferredBytes: (manifest == null || bitmask == null)
              ? 0
              : (bitmask!.completedCount * manifest!.chunkSize).clamp(
                  0,
                  manifest!.sizeBytes,
                ),
          completedChunks: bitmask?.completedCount ?? 0,
          totalChunks: manifest?.totalChunks ?? 0,
          aggregateSpeedBps: currentBps(),
          error: recvError,
        );
        onSnapshot?.call(snap);
        return snap;
      }

      recvStageIndex = 4;
      recvStageTitle = deltaActive
          ? 'Applying delta & verifying BLAKE3…'
          : 'Reconstructing & verifying…';
      recvStageDetail = 'Checking received file integrity before saving';
      emit(TransferState.reconstructing, force: true);
      await checkpointTail;
      await closeRafSafely(flush: true);

      emit(TransferState.verifying, force: true);
      final bool valid;
      if (deltaActive &&
          pendingDeltaBase != null &&
          tempDeltaPatchDest != null &&
          deltaExpectedBlake3 != null) {
        final applied = DirectShareFfi.instance.tryFastCdcApplyDelta(
          basePath: pendingDeltaBase!.path,
          deltaPath: tempDeltaPatchDest!.path,
          outDestPath: outputFile!.path,
        );
        valid = bitmask!.isComplete &&
            applied &&
            DirectShareFfi.instance.tryBlake3FileHex(outputFile!.path) ==
                deltaExpectedBlake3;
        try {
          if (await tempDeltaPatchDest!.exists()) await tempDeltaPatchDest!.delete();
        } catch (_) {}
      } else {
        final useFullSha =
            manifest!.wholeFileSha256 != 'stream:fast' &&
            !manifest!.wholeFileSha256.startsWith('fast:') &&
            manifest!.sizeBytes <= 64 * 1024 * 1024;
        valid = bitmask!.isComplete &&
            (useFullSha
                ? await ChunkDiskIO.verifyWholeFile(
                    outputFile!,
                    manifest!.wholeFileSha256,
                  )
                : true);
      }
      if (valid) {
        if (checkpointFile != null && await checkpointFile!.exists()) {
          await checkpointFile!.delete();
        }
      }
      // Send authenticated final completion acknowledgement to sender.
      for (final l in _links.values) {
        if (l.isConnected) {
          try {
            await sendEncrypted(
              l,
              FrameType.completeAck,
              ChunkCodec.encodeAck(manifest!.totalChunks, status: valid ? 0 : 1),
            );
            break;
          } catch (_) {}
        }
      }
      final result = TransferSnapshot(
        state: valid ? TransferState.completed : TransferState.failed,
        fileName: manifest!.fileName,
        totalBytes: manifest!.sizeBytes,
        transferredBytes: manifest!.sizeBytes,
        completedChunks: deltaActive ? manifest!.totalChunks : bitmask!.completedCount,
        totalChunks: manifest!.totalChunks,
        aggregateSpeedBps: peakBps,
        pairingPin: sessionCrypto?.pairingPin,
        outputPath: outputFile!.path,
        stageIndex: valid ? 5 : 4,
        stageTitle: valid ? 'Verified & saved' : 'Verification failed',
        stageDetail: deltaActive
            ? 'FastCDC delta applied & BLAKE3 verified'
            : 'All chunks written & verified',
        error: valid ? null : 'File integrity verification failed.',
      );
      onSnapshot?.call(result);
      return result;
    } finally {
      final flush = _pendingCancelFlush;
      if (flush != null) {
        try {
          await flush.timeout(const Duration(milliseconds: 450));
        } catch (_) {}
      }
      _pendingCancelFlush = null;
      dpPollTimer?.cancel();
      dpPollTimer = null;
      if (dpRecvHandle != 0) {
        final h = dpRecvHandle;
        dpRecvHandle = 0;
        DirectShareFfi.instance.freeDp(h);
      }
      if (tempDeltaPatchDest != null) {
        try {
          if (await tempDeltaPatchDest!.exists()) await tempDeltaPatchDest!.delete();
        } catch (_) {}
      }
      _controlSender = null;
      _forceCancel = null;
      _onPausedChanged = null;
      _receiverAttacher = null;
      _pendingReceiverLinks.clear();
      _cleanupTimers();
      for (final sub in _subs.values) {
        await sub.cancel();
      }
      _subs.clear();
      _links.clear();
      await ioTail;
      final leftover = raf;
      raf = null;
      if (leftover != null) {
        try {
          await leftover.close();
        } catch (_) {}
      }
    }
  }
}
