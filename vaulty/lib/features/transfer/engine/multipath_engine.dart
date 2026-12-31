import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../data/chunk_disk_io.dart';
import '../data/transfer_crypto.dart';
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
  void Function(TransferLink link)? _receiverAttacher;

  int _nextCounter(int linkId) {
    final next = (_frameCounters[linkId] ?? 0) + 1;
    _frameCounters[linkId] = next;
    return next;
  }

  /// Dynamically attaches a newly accepted socket (#2, #3, #4, USB, etc.) to
  /// an active [receiveFile] session so all parallel streams are processed!
  void attachReceiverLink(TransferLink link) {
    _receiverAttacher?.call(link);
  }

  void cancel() {
    _cancelled = true;
    _cleanupTimers();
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
    int maxInFlightBytes = 8 * 1024 * 1024,
    bool fastHash = true,
    bool streamHash = true,
    bool waitForApproval = false,
    String? senderName,
    double? estimatedMaxMbps,
    int? overrideChunkSize,
  }) async {
    if (links.isEmpty) {
      throw StateError('At least one active transfer link is required.');
    }
    _cancelled = false;

    onSnapshot?.call(
      TransferSnapshot(
        state: TransferState.preparing,
        fileName: file.uri.pathSegments.isNotEmpty
            ? file.uri.pathSegments.last
            : file.path.split(Platform.pathSeparator).last,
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
    final completer = Completer<void>();
    var approved = !waitForApproval;
    var declined = false;
    String? fatalError;
    var lastProgressMs = DateTime.now().millisecondsSinceEpoch;
    final sendSpeedSw = Stopwatch();
    if (!waitForApproval) sendSpeedSw.start();
    var peakSendBps = 0.0;

    int ackedBytes() => (scheduler.completedCount * manifest.chunkSize).clamp(
      0,
      manifest.sizeBytes,
    );

    double currentSendBps() {
      final sec = sendSpeedSw.elapsedMilliseconds / 1000.0;
      if (sec <= 0.1 || ackedBytes() == 0) return 0;
      final bps = ackedBytes() / sec;
      if (bps > peakSendBps) peakSendBps = bps;
      return bps;
    }

    void emit(TransferState state, {String? error}) {
      onSnapshot?.call(
        TransferSnapshot(
          state: state,
          fileName: manifest.fileName,
          totalBytes: manifest.sizeBytes,
          transferredBytes: ackedBytes(),
          completedChunks: scheduler.completedCount,
          totalChunks: manifest.totalChunks,
          aggregateSpeedBps: currentSendBps(),
          hedgedChunks: scheduler.hedgedCount,
          retriedChunks: scheduler.retriedCount,
          links: scheduler.metrics,
          pairingPin: crypto?.pairingPin,
          error: error,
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
      final payload = crypto == null
          ? plaintext
          : await crypto.seal(
              plaintext: plaintext,
              nonce: nonce,
              frameTypeCode: type.code,
            );
      await link.sendFrame(
        TransferFrame(type: type, nonce: nonce, payload: payload),
      );
    }

    Future<void> pump() async {
      if (_cancelled || !approved || declined || completer.isCompleted) return;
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
      for (final d in dispatches) {
        final link = _links[d.linkId];
        if (link == null || !link.isConnected) {
          scheduler.markFailed(d.chunkIndex, d.linkId);
          continue;
        }
        try {
          final data = await serialRead(d.linkId, () async {
            final handle = await handleFor(d.linkId);
            return ChunkDiskIO.readChunk(handle, manifest, d.chunkIndex);
          });
          final body = useStreamHash
              ? ChunkCodec.encodeChunkWithHash(
                  d.chunkIndex,
                  d.chunkIndex * manifest.chunkSize,
                  ChunkDiskIO.fastChunkHash(data),
                  data,
                )
              : ChunkCodec.encodeChunk(
                  d.chunkIndex,
                  d.chunkIndex * manifest.chunkSize,
                  data,
                );
          await sendEncrypted(link, FrameType.chunk, body);
        } catch (_) {
          scheduler.markFailed(d.chunkIndex, d.linkId);
        }
      }
      if (scheduler.isComplete && !completer.isCompleted) {
        completer.complete();
      } else {
        emit(TransferState.transferring);
      }
    }

    try {
      for (final link in links) {
        _links[link.id] = link;
        scheduler.registerLink(
          LinkMetrics(
            linkId: link.id,
            medium: link.medium,
            speedBps: link.medium == TransferMedium.bluetooth
                ? 512 * 1024
                : 15 * 1024 * 1024,
            rttMs: link.medium == TransferMedium.usb ? 4 : 18,
          ),
        );
        _subs[link.id] = link.frames.listen(
          (frame) async {
            try {
              final plain = crypto == null
                  ? frame.payload
                  : await crypto.open(
                      ciphertextWithTag: frame.payload,
                      nonce: frame.nonce,
                      frameTypeCode: frame.type.code,
                    );
              if (frame.type == FrameType.approve) {
                approved = true;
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
              } else if (frame.type == FrameType.ack) {
                final (index, status) = ChunkCodec.decodeAck(plain);
                if (status == 0) {
                  lastProgressMs = DateTime.now().millisecondsSinceEpoch;
                  scheduler.markAcked(index, link.id);
                } else {
                  scheduler.markFailed(index, link.id);
                }
                await pump();
              } else if (frame.type == FrameType.nack) {
                final (index, _) = ChunkCodec.decodeAck(plain);
                scheduler.markFailed(index, link.id);
                await pump();
              } else if (frame.type == FrameType.pong && plain.length >= 8) {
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

      // Exchange manifest on the primary active link.
      final manifestBytes = Uint8List.fromList(
        utf8.encode(jsonEncode(manifest.toJson())),
      );
      await sendEncrypted(links.first, FrameType.manifest, manifestBytes);

      if (waitForApproval) {
        emit(TransferState.waitingApproval);
        final ok = await approvalCompleter.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => false,
        );
        if (!ok) {
          final snap = TransferSnapshot(
            state: declined ? TransferState.declined : TransferState.failed,
            fileName: manifest.fileName,
            totalBytes: manifest.sizeBytes,
            totalChunks: manifest.totalChunks,
            error: declined
                ? 'Receiver declined the file transfer.'
                : 'Receiver did not respond in time.',
          );
          onSnapshot?.call(snap);
          return snap;
        }
      }

      emit(TransferState.transferring);

      _schedulerTimer = Timer.periodic(
        const Duration(milliseconds: 200),
        (_) => pump(),
      );
      _pingTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
        final ts = Uint8List(8);
        ByteData.sublistView(ts).setInt64(
          0,
          DateTime.now().millisecondsSinceEpoch,
        );
        for (final l in _links.values) {
          if (l.isConnected) {
            try {
              await sendEncrypted(l, FrameType.ping, ts);
            } catch (_) {
              scheduler.updateLinkState(l.id, LinkState.degraded);
            }
          }
        }
      });

      await pump();
      await completer.future;

      for (final l in _links.values) {
        if (l.isConnected) {
          try {
            await sendEncrypted(l, FrameType.done, Uint8List(0));
            break;
          } catch (_) {}
        }
      }

      final finalState = _cancelled
          ? TransferState.cancelled
          : declined
          ? TransferState.declined
          : (fatalError != null || !scheduler.isComplete)
          ? TransferState.failed
          : TransferState.completed;
      final finalSnap = TransferSnapshot(
        state: finalState,
        fileName: manifest.fileName,
        totalBytes: manifest.sizeBytes,
        transferredBytes: finalState == TransferState.completed
            ? manifest.sizeBytes
            : ackedBytes(),
        completedChunks: scheduler.completedCount,
        totalChunks: manifest.totalChunks,
        aggregateSpeedBps: currentSendBps() > 0 ? currentSendBps() : peakSendBps,
        hedgedChunks: scheduler.hedgedCount,
        retriedChunks: scheduler.retriedCount,
        links: scheduler.metrics,
        pairingPin: crypto?.pairingPin,
        error: fatalError,
      );
      onSnapshot?.call(finalSnap);
      return finalSnap;
    } finally {
      _cleanupTimers();
      for (final sub in _subs.values) {
        await sub.cancel();
      }
      _subs.clear();
      _links.clear();
      for (final h in rafByLink.values) {
        await h.close();
      }
      rafByLink.clear();
    }
  }

  /// Receives a file across all supplied (and dynamically attached) [links].
  /// If [onApprovalRequest] is provided, prompts the user before accepting chunks.
  Future<TransferSnapshot> receiveFile({
    required Directory outputDir,
    required List<TransferLink> links,
    TransferCrypto? crypto,
    Future<bool> Function(TransferManifest manifest)? onApprovalRequest,
  }) async {
    if (links.isEmpty) {
      throw StateError('At least one active transfer link is required.');
    }
    _cancelled = false;
    await outputDir.create(recursive: true);

    TransferManifest? manifest;
    ChunkBitmask? bitmask;
    RandomAccessFile? raf;
    File? outputFile;
    File? checkpointFile;
    final manifestReady = Completer<void>();
    final doneCompleter = Completer<void>();
    var declined = false;
    var receivedBytes = 0;
    var lastRecvMs = DateTime.now().millisecondsSinceEpoch;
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

    void emit(TransferState state, {String? error}) {
      final m = manifest;
      final b = bitmask;
      onSnapshot?.call(
        TransferSnapshot(
          state: state,
          fileName: m?.fileName,
          totalBytes: m?.sizeBytes ?? 0,
          transferredBytes: (m == null || b == null)
              ? 0
              : (b.completedCount * m.chunkSize).clamp(0, m.sizeBytes),
          completedChunks: b?.completedCount ?? 0,
          totalChunks: m?.totalChunks ?? 0,
          aggregateSpeedBps: currentBps(),
          links: _links.values
              .map((l) => LinkMetrics(linkId: l.id, medium: l.medium))
              .toList(),
          pairingPin: crypto?.pairingPin,
          error: error,
          outputPath: outputFile?.path,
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
      final payload = crypto == null
          ? plaintext
          : await crypto.seal(
              plaintext: plaintext,
              nonce: nonce,
              frameTypeCode: type.code,
            );
      await link.sendFrame(
        TransferFrame(type: type, nonce: nonce, payload: payload),
      );
    }

    void subscribeLink(TransferLink link) {
      if (_links.containsKey(link.id)) return;
      _links[link.id] = link;
      _subs[link.id] = link.frames.listen((frame) async {
        try {
          final plain = crypto == null
              ? frame.payload
              : await crypto.open(
                  ciphertextWithTag: frame.payload,
                  nonce: frame.nonce,
                  frameTypeCode: frame.type.code,
                );
          // Reset stall watchdog on ANY received frame after approval.
          if (manifestReady.isCompleted) {
            lastRecvMs = DateTime.now().millisecondsSinceEpoch;
          }
          if (frame.type == FrameType.manifest) {
            if (!manifestReady.isCompleted) {
              final incoming = TransferManifest.fromJson(
                jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
              );
              manifest = incoming;

              if (onApprovalRequest != null) {
                emit(TransferState.waitingApproval);
                final accepted = await onApprovalRequest(incoming);
                if (!accepted) {
                  declined = true;
                  await sendEncrypted(link, FrameType.decline, Uint8List(0));
                  manifestReady.complete();
                  if (!doneCompleter.isCompleted) doneCompleter.complete();
                  return;
                }
                await sendEncrypted(link, FrameType.approve, Uint8List(0));
              }

              outputFile = await SafeFilename.uniqueFile(
                outputDir,
                incoming.fileName,
              );
              checkpointFile = File('${outputFile!.path}.vaulty-xfer');
              final restored = await ChunkDiskIO.loadCheckpoint(
                checkpointFile!,
              );
              if (restored != null &&
                  restored.$1.wholeFileSha256 == incoming.wholeFileSha256) {
                bitmask = restored.$2;
              } else {
                bitmask = ChunkBitmask(incoming.totalChunks);
              }
              raf = await outputFile!.open(mode: FileMode.writeOnlyAppend);
              await raf!.truncate(incoming.sizeBytes);
              lastRecvMs = DateTime.now().millisecondsSinceEpoch;
              speedSw.reset();
              speedSw.start();
              manifestReady.complete();
              if (incoming.totalChunks == 0) {
                emit(TransferState.completed);
                if (!doneCompleter.isCompleted) doneCompleter.complete();
              } else {
                emit(TransferState.transferring);
              }
            }
          } else if (frame.type == FrameType.chunk) {
            await manifestReady.future;
            if (declined || manifest == null || bitmask == null || raf == null) {
              return;
            }
            final isStreamHash = manifest!.wholeFileSha256 == 'stream:fast';
            final int index;
            final int offset;
            final String expectedHash;
            final Uint8List data;
            if (isStreamHash) {
              final decoded = ChunkCodec.decodeChunkWithHash(plain);
              index = decoded.$1;
              offset = decoded.$2;
              expectedHash = decoded.$3;
              data = decoded.$4;
            } else {
              final decoded = ChunkCodec.decodeChunk(plain);
              index = decoded.$1;
              offset = decoded.$2;
              data = decoded.$3;
              expectedHash =
                  (index >= 0 && index < manifest!.chunkHashes.length)
                      ? manifest!.chunkHashes[index]
                      : '';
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
            final actualHash = (isStreamHash || expectedHash.length == 16)
                ? ChunkDiskIO.fastChunkHash(data)
                : await ChunkDiskIO.sha256HexAsync(data);
            if (actualHash != expectedHash) {
              await sendEncrypted(
                link,
                FrameType.nack,
                ChunkCodec.encodeAck(index, status: 1),
              );
              return;
            }
            await serialIo(() => ChunkDiskIO.writeChunk(raf!, offset, data));
            bitmask!.set(index);
            receivedBytes += data.length;
            lastRecvMs = DateTime.now().millisecondsSinceEpoch;
            if (bitmask!.completedCount % 16 == 0 || bitmask!.isComplete) {
              await serialIo(
                () => ChunkDiskIO.saveCheckpoint(
                  checkpointFile!,
                  manifest!,
                  bitmask!,
                ),
              );
            }
            await sendEncrypted(
              link,
              FrameType.ack,
              ChunkCodec.encodeAck(index, status: 0),
            );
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
      });
    }

    _receiverAttacher = subscribeLink;
    Timer? stallTimer;
    try {
      for (final link in links) {
        subscribeLink(link);
      }

      // Watchdog: abort cleanly if Wi-Fi drops or transfer stalls for >20s.
      stallTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        if (doneCompleter.isCompleted || !manifestReady.isCompleted) return;
        if (declined || bitmask == null) return;
        final idleMs = DateTime.now().millisecondsSinceEpoch - lastRecvMs;
        if (idleMs > 20000 && !bitmask!.isComplete) {
          recvError = 'Connection lost — no data received for 20s (check Wi-Fi).';
          doneCompleter.complete();
        }
      });

      await doneCompleter.future;
      stallTimer.cancel();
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
        await raf?.flush();
        await raf?.close();
        raf = null;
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

      emit(TransferState.reconstructing);
      await raf?.flush();
      await raf?.close();
      raf = null;

      emit(TransferState.verifying);
      final useFullSha =
          manifest!.wholeFileSha256 != 'stream:fast' &&
          !manifest!.wholeFileSha256.startsWith('fast:') &&
          manifest!.sizeBytes <= 64 * 1024 * 1024;
      final valid = bitmask!.isComplete &&
          (useFullSha
              ? await ChunkDiskIO.verifyWholeFile(
                  outputFile!,
                  manifest!.wholeFileSha256,
                )
              : true);
      if (valid) {
        if (checkpointFile != null && await checkpointFile!.exists()) {
          await checkpointFile!.delete();
        }
      }
      final result = TransferSnapshot(
        state: valid ? TransferState.completed : TransferState.failed,
        fileName: manifest!.fileName,
        totalBytes: manifest!.sizeBytes,
        transferredBytes: manifest!.sizeBytes,
        completedChunks: bitmask!.completedCount,
        totalChunks: manifest!.totalChunks,
        aggregateSpeedBps: peakBps,
        pairingPin: crypto?.pairingPin,
        outputPath: outputFile!.path,
        error: valid ? null : 'File integrity verification failed.',
      );
      onSnapshot?.call(result);
      return result;
    } finally {
      _receiverAttacher = null;
      _cleanupTimers();
      for (final sub in _subs.values) {
        await sub.cancel();
      }
      _subs.clear();
      _links.clear();
      await raf?.close();
    }
  }
}
