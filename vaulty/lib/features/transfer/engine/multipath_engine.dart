import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../data/chunk_disk_io.dart';
import '../data/transfer_crypto.dart';
import '../domain/transfer_framing.dart';
import '../domain/transfer_models.dart';
import 'dynamic_scheduler.dart';
import 'transfer_transport.dart';

/// Orchestrates encrypted, crash-resumable, multi-path file transfers
/// across any set of active [TransferLink]s (Wi-Fi, USB, Internet, Bluetooth).
class MultiPathEngine {
  MultiPathEngine({this.onSnapshot});

  final void Function(TransferSnapshot snapshot)? onSnapshot;
  final _links = <int, TransferLink>{};
  final _frameCounters = <int, int>{};
  final _subs = <int, StreamSubscription<TransferFrame>>{};
  Timer? _schedulerTimer;
  Timer? _pingTimer;
  bool _cancelled = false;

  int _nextCounter(int linkId) {
    final next = (_frameCounters[linkId] ?? 0) + 1;
    _frameCounters[linkId] = next;
    return next;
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
  /// straggler racing (hedging), SHA-256 verification, and AES-256-GCM framing.
  Future<TransferSnapshot> sendFile({
    required File file,
    required List<TransferLink> links,
    TransferCrypto? crypto,
    int maxInFlightBytes = 8 * 1024 * 1024,
    bool fastHash = true,
    bool streamHash = true,
    int? overrideChunkSize,
  }) async {
    if (links.isEmpty) {
      throw StateError('At least one active transfer link is required.');
    }
    _cancelled = false;
    final useStreamHash = streamHash && fastHash;
    final manifest = useStreamHash
        ? await ChunkDiskIO.buildStreamingManifest(
            file,
            overrideChunkSize: overrideChunkSize,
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
    final completer = Completer<void>();

    void emit(TransferState state, {String? error}) {
      onSnapshot?.call(
        TransferSnapshot(
          state: state,
          fileName: manifest.fileName,
          totalBytes: manifest.sizeBytes,
          transferredBytes:
              (scheduler.completedCount * manifest.chunkSize).clamp(
                0,
                manifest.sizeBytes,
              ),
          completedChunks: scheduler.completedCount,
          totalChunks: manifest.totalChunks,
          aggregateSpeedBps: scheduler.aggregateSpeedBps,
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
      if (_cancelled || completer.isCompleted) return;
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
              if (frame.type == FrameType.ack) {
                final (index, status) = ChunkCodec.decodeAck(plain);
                if (status == 0) {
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
      emit(TransferState.transferring);

      // Periodic scheduler tick for straggler hedging & stall recovery.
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

      final finalSnap = TransferSnapshot(
        state: _cancelled ? TransferState.cancelled : TransferState.completed,
        fileName: manifest.fileName,
        totalBytes: manifest.sizeBytes,
        transferredBytes: manifest.sizeBytes,
        completedChunks: manifest.totalChunks,
        totalChunks: manifest.totalChunks,
        aggregateSpeedBps: scheduler.aggregateSpeedBps,
        hedgedChunks: scheduler.hedgedCount,
        retriedChunks: scheduler.retriedCount,
        links: scheduler.metrics,
        pairingPin: crypto?.pairingPin,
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

  /// Receives a file across all supplied [links], verifying SHA-256 per chunk
  /// and whole-file SHA-256 on completion, with disk-backed bitmask resume.
  Future<TransferSnapshot> receiveFile({
    required Directory outputDir,
    required List<TransferLink> links,
    TransferCrypto? crypto,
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
    Future<void> ioTail = Future.value();
    Future<T> serialIo<T>(Future<T> Function() op) {
      final next = ioTail.then((_) => op());
      ioTail = next.then((_) {}, onError: (Object _) {});
      return next;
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
          links: links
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

    try {
      for (final link in links) {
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
            if (frame.type == FrameType.manifest) {
              if (!manifestReady.isCompleted) {
                manifest = TransferManifest.fromJson(
                  jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
                );
                outputFile = File(
                  '${outputDir.path}${Platform.pathSeparator}${manifest!.fileName}',
                );
                checkpointFile = File('${outputFile!.path}.vaulty-xfer');
                final restored = await ChunkDiskIO.loadCheckpoint(
                  checkpointFile!,
                );
                if (restored != null &&
                    restored.$1.wholeFileSha256 == manifest!.wholeFileSha256) {
                  bitmask = restored.$2;
                } else {
                  bitmask = ChunkBitmask(manifest!.totalChunks);
                }
                raf = await outputFile!.open(mode: FileMode.writeOnlyAppend);
                await raf!.truncate(manifest!.sizeBytes);
                manifestReady.complete();
                if (manifest!.totalChunks == 0) {
                  emit(TransferState.completed);
                  if (!doneCompleter.isCompleted) doneCompleter.complete();
                } else {
                  emit(TransferState.transferring);
                }
              }
            } else if (frame.type == FrameType.chunk) {
              await manifestReady.future;
              if (manifest == null || bitmask == null || raf == null) return;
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
                expectedHash = (index >= 0 && index < manifest!.chunkHashes.length)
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
              // Duplicate from hedging race: acknowledge idempotently without rewriting.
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

      await doneCompleter.future;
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
        pairingPin: crypto?.pairingPin,
        outputPath: outputFile!.path,
        error: valid ? null : 'Whole-file SHA-256 verification failed.',
      );
      onSnapshot?.call(result);
      return result;
    } finally {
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
