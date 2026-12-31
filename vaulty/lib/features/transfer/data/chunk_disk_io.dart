import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import '../domain/transfer_models.dart';
import 'direct_share_ffi.dart';

String _sha256HexSync(Uint8List bytes) =>
    DirectShareFfi.instance.trySha256Hex(bytes) ??
    sha256.convert(bytes).toString();

/// Ultra-fast 64-bit integrity checksum (FNV-1a / Murmur-style mix) for wire-speed
/// per-chunk verification without saturating CPU cores on 1+ GB files.
/// Bit-for-bit identical to Rust `ds_hash_and_lz4_compress` / `vaulty_fast_chunk_hash`.
String _fastChunkHashSync(Uint8List bytes) {
  var h1 = 0x811c9dc5;
  var h2 = 0xcbf29ce4;
  final len = bytes.length;
  final bd = ByteData.sublistView(bytes);
  var i = 0;
  for (; i + 4 <= len; i += 4) {
    final w = bd.getUint32(i, Endian.little);
    h1 = ((h1 ^ w) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ (w >> 16) ^ (i & 0xFFFF)) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  for (; i < len; i++) {
    h1 = ((h1 ^ bytes[i]) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ bytes[i]) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
}

/// Zero-copy offset-based disk I/O with adaptive lossless compression:
/// - **LZ4 (pure Rust via FFI)**: ~500–900 MB/s compress, ~1.5–3 GB/s decompress!
///   Wrapped with self-describing 6-byte magic header `[0x56, 0x4C ('VL')][origLen: 4B BE]`.
/// - **Zlib adaptive fallback**: Used on slow links (<20 MB/s) when best ratio wins,
///   and automatically accepted on receive for 100% backward compatibility with older APKs.
/// - **Entropy pre-probe (~2–5 us)**: Immediately bypasses encrypted, random, or
///   already-compressed chunks without burning CPU on megabytes of data.
class ChunkDiskIO {
  static final _fastZlib = ZLibCodec(level: 1);
  static final _ratioZlib = ZLibCodec(level: 4);

  /// 2-byte magic prefix distinguishing Rust LZ4-framed chunks inside `FrameType.compressedChunk`
  /// from legacy raw Zlib payloads (`0x78 ...`). Note `0x56 0x4C` never collides with Zlib CMF/FLG!
  static const int lz4Magic0 = 0x56; // 'V'
  static const int lz4Magic1 = 0x4C; // 'L'
  static const int lz4HeaderBytes = 6;

  static const _preCompressedExts = <String>{
    'jpg', 'jpeg', 'png', 'webp', 'heic', 'heif', 'avif', 'gif',
    'mp4', 'mkv', 'mov', 'webm', 'avi', 'm4v', '3gp',
    'mp3', 'aac', 'ogg', 'opus', 'flac', 'm4a', 'wav',
    'zip', 'gz', 'bz2', '7z', 'rar', 'xz', 'zst', 'lz4', 'apk', 'aab', 'ipa',
    'pdf', 'docx', 'xlsx', 'pptx', 'epub', 'woff2',
  };

  /// Returns true when [fileName] is worth attempting lossless compression at [estThroughputMbps].
  /// Delegates to Rust `direct_share_core` (`ds_select_compression`) when loaded.
  static bool isCompressible(
    String fileName, {
    double estThroughputMbps = 25.0,
  }) {
    final ffi = DirectShareFfi.instance;
    if (ffi.isNativeLoaded) {
      return ffi.selectCompressionMode(
            fileName: fileName,
            logicalCores: Platform.numberOfProcessors,
            estThroughputMbps: estThroughputMbps,
          ) !=
          0;
    }
    if (estThroughputMbps >= 220.0) return false;
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return true;
    return !_preCompressedExts.contains(
      fileName.substring(dot + 1).toLowerCase(),
    );
  }

  /// Wraps a raw LZ4 block with its 6-byte self-describing header.
  static Uint8List wrapLz4(Uint8List lz4Payload, int originalLen) {
    final out = Uint8List(lz4HeaderBytes + lz4Payload.length);
    out[0] = lz4Magic0;
    out[1] = lz4Magic1;
    ByteData.sublistView(out, 2, 6).setUint32(0, originalLen, Endian.big);
    out.setRange(lz4HeaderBytes, out.length, lz4Payload);
    return out;
  }

  static bool isLz4Framed(Uint8List wire) =>
      wire.length >= lz4HeaderBytes &&
      wire[0] == lz4Magic0 &&
      wire[1] == lz4Magic1;

  /// Fused **single-FFI-crossing** fast hash + entropy probe + adaptive lossless compression.
  ///
  /// - When `peerSupportsLz4 && ffi.hasLz4`: runs hash + entropy + LZ4 in one native Rust call.
  ///   On slow links (`estThroughputMbps < 20.0`) with multi-core CPUs, also checks Zlib-4
  ///   and picks whichever achieves the smallest wire payload!
  /// - Otherwise: uses fast Zlib-1 only if it saves >= 8% (backward-compatible with older APKs).
  static (Uint8List wireData, bool compressed, String hash16) hashAndMaybeCompress(
    Uint8List data, {
    required bool tryCompress,
    required bool peerSupportsLz4,
    double estThroughputMbps = 25.0,
  }) {
    final ffi = DirectShareFfi.instance;
    final wantLz4 = tryCompress && peerSupportsLz4 && ffi.hasLz4;

    // Fast path: 1 single crossing into Rust computes hash + entropy probe + LZ4!
    if (ffi.hasLz4) {
      final res = ffi.tryHashAndLz4Compress(
        data,
        tryCompress: wantLz4 && estThroughputMbps < 220.0,
      );
      if (res != null) {
        final (hash16, lz4Raw) = res;
        if (tryCompress && !peerSupportsLz4 && data.length >= 4096) {
          // Legacy peer expects Zlib — still use Rust entropy probe to avoid wasting CPU!
          final looksCompressible = ffi.tryIsCompressibleSample(data) ?? true;
          if (!looksCompressible) return (data, false, hash16);
          final (z, ok) = maybeCompressZlib(data, highRatio: estThroughputMbps < 20.0);
          return (z, ok, hash16);
        }
        if (lz4Raw != null) {
          // On slow links (< 20 MB/s) with >=4 cores, pick Zlib-4 if it beats LZ4 by >= 12%.
          if (estThroughputMbps < 20.0 &&
              Platform.numberOfProcessors >= 4 &&
              data.length <= 4 * 1024 * 1024) {
            final z = Uint8List.fromList(_ratioZlib.encode(data));
            if (z.length * 100 < lz4Raw.length * 88) {
              return (z, true, hash16);
            }
          }
          final wrapped = wrapLz4(lz4Raw, data.length);
          if (wrapped.length * 100 < data.length * 95) {
            return (wrapped, true, hash16);
          }
        }
        return (data, false, hash16);
      }
    }

    // Pure-Dart fallback (or when only vaulty_rust_chunker is loaded).
    final hash16 = fastChunkHash(data);
    if (!tryCompress || estThroughputMbps >= 220.0 || data.length < 4096) {
      return (data, false, hash16);
    }
    final (wire, ok) = maybeCompressZlib(data, highRatio: estThroughputMbps < 20.0);
    return (wire, ok, hash16);
  }

  /// Compresses [data] with Zlib only if it saves >= 8% (backward-compatible).
  static (Uint8List bytes, bool compressed) maybeCompress(Uint8List data) {
    final ffi = DirectShareFfi.instance;
    if (ffi.hasLz4 && data.length >= 4096) {
      final lz4 = ffi.tryLz4Compress(data);
      if (lz4 != null) {
        final wrapped = wrapLz4(lz4, data.length);
        if (wrapped.length * 100 < data.length * 94) {
          return (wrapped, true);
        }
      }
      return (data, false);
    }
    return maybeCompressZlib(data);
  }

  static (Uint8List bytes, bool compressed) maybeCompressZlib(
    Uint8List data, {
    bool highRatio = false,
  }) {
    if (data.length < 4096) return (data, false);
    final out = Uint8List.fromList(
      (highRatio ? _ratioZlib : _fastZlib).encode(data),
    );
    if (out.length < (data.length * 0.92).round()) {
      return (out, true);
    }
    return (data, false);
  }

  /// Decompresses either an LZ4-framed payload (`VL` header) or legacy raw Zlib payload.
  static Uint8List decompress(Uint8List wire) {
    if (isLz4Framed(wire)) {
      final origLen = ByteData.sublistView(wire, 2, 6).getUint32(0, Endian.big);
      final body = Uint8List.sublistView(wire, lz4HeaderBytes);
      final dec = DirectShareFfi.instance.tryLz4Decompress(body, origLen);
      if (dec == null) {
        throw const FormatException('LZ4 native decompression unavailable or corrupt');
      }
      return dec;
    }
    return Uint8List.fromList(_fastZlib.decode(wire));
  }

  /// Fused **single-FFI-crossing** decompress + wire-compatible fast hash on receive.
  static (Uint8List bytes, String hash16) decompressAndHash(
    Uint8List wire, {
    required bool isCompressed,
    required bool needFastHash,
  }) {
    if (!isCompressed) {
      return (wire, needFastHash ? fastChunkHash(wire) : '');
    }
    if (isLz4Framed(wire)) {
      final origLen = ByteData.sublistView(wire, 2, 6).getUint32(0, Endian.big);
      final body = Uint8List.sublistView(wire, lz4HeaderBytes);
      final res = DirectShareFfi.instance.tryLz4DecompressAndHash(body, origLen);
      if (res != null) {
        return res;
      }
      throw const FormatException('LZ4 native decompression failed or corrupt');
    }
    final data = Uint8List.fromList(_fastZlib.decode(wire));
    return (data, needFastHash ? fastChunkHash(data) : '');
  }

  static String sha256Hex(Uint8List bytes) => _sha256HexSync(bytes);

  /// Wire-compatible fast 64-bit chunk hash — accelerated via native Rust
  /// `vaulty_rust_chunker` when loaded, with identical pure-Dart fallback.
  static String fastChunkHash(Uint8List bytes) =>
      DirectShareFfi.instance.tryFastChunkHashHex(bytes) ??
      _fastChunkHashSync(bytes);

  /// Uses native Rust SHA-256 directly when loaded (avoids Isolate buffer copy);
  /// otherwise offloads to a background isolate when chunk size >= 256 KB.
  static Future<String> sha256HexAsync(Uint8List bytes) {
    final native = DirectShareFfi.instance.trySha256Hex(bytes);
    if (native != null) return Future.value(native);
    return bytes.length >= 256 * 1024
        ? Isolate.run(() => sha256.convert(bytes).toString())
        : Future.value(sha256.convert(bytes).toString());
  }

  /// Builds a lightweight metadata-only manifest in ~0.1 ms with zero disk reads.
  /// Chunk hashes are computed on the fly as each chunk is streamed over the wire.
  static Future<TransferManifest> buildStreamingManifest(
    File file, {
    int? overrideChunkSize,
    String? senderName,
    double? estimatedMaxMbps,
    List<String> mediums = const [],
  }) async {
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException('Not a regular file', file.path);
    }
    final size = stat.size;
    final chunkSize =
        overrideChunkSize ??
        DirectShareFfi.instance.adaptiveChunkSize(
          fileBytes: size,
          estThroughputMbps: estimatedMaxMbps ?? 25.0,
          activeTransports: mediums.isEmpty ? 1 : mediums.length,
        );
    final totalChunks = size == 0 ? 0 : ((size + chunkSize - 1) ~/ chunkSize);
    final name = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : file.path.split(Platform.pathSeparator).last;
    return TransferManifest(
      transferId: const Uuid().v4(),
      fileName: name.isEmpty ? 'vaulty-file' : name,
      sizeBytes: size,
      chunkSize: chunkSize,
      totalChunks: totalChunks,
      wholeFileSha256: 'stream:fast',
      chunkHashes: const [],
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      sourceModifiedMs: stat.modified.millisecondsSinceEpoch,
      senderName: senderName,
      estimatedMaxMbps: estimatedMaxMbps,
      mediums: mediums,
    );
  }

  /// Computes a [TransferManifest] by streaming the file one chunk at a time.
  /// Uses fast per-chunk checksums for wire-speed transfers; full SHA-256 is
  /// computed automatically for files <= 64 MB.
  static Future<TransferManifest> buildManifest(
    File file, {
    int? overrideChunkSize,
    bool fastHash = false,
  }) async {
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException('Not a regular file', file.path);
    }
    final size = stat.size;
    final chunkSize =
        overrideChunkSize ??
        DirectShareFfi.instance.adaptiveChunkSize(fileBytes: size);
    final totalChunks = size == 0 ? 0 : ((size + chunkSize - 1) ~/ chunkSize);
    final chunkHashes = <String>[];
    final computeFullSha = !fastHash && size <= 64 * 1024 * 1024;
    final wholeOutput = computeFullSha ? _DigestSink() : null;
    final wholeHasher =
        computeFullSha ? sha256.startChunkedConversion(wholeOutput!) : null;

    final raf = await file.open(mode: FileMode.read);
    try {
      for (var i = 0; i < totalChunks; i++) {
        final expected = size - (i * chunkSize);
        final len = expected < chunkSize ? expected : chunkSize;
        final chunk = await raf.read(len);
        if (chunk.length != len) {
          throw FileSystemException(
            'Source file changed while building manifest',
            file.path,
          );
        }
        chunkHashes.add(
          fastHash ? fastChunkHash(chunk) : await sha256HexAsync(chunk),
        );
        wholeHasher?.add(chunk);
      }
    } finally {
      await raf.close();
    }
    wholeHasher?.close();

    final name = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : file.path.split(Platform.pathSeparator).last;

    return TransferManifest(
      transferId: const Uuid().v4(),
      fileName: name.isEmpty ? 'vaulty-file' : name,
      sizeBytes: size,
      chunkSize: chunkSize,
      totalChunks: totalChunks,
      wholeFileSha256: computeFullSha
          ? wholeOutput!.digest.toString()
          : 'fast:${chunkHashes.length}:${chunkHashes.join(',').hashCode.toRadixString(16)}',
      chunkHashes: chunkHashes,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      sourceModifiedMs: stat.modified.millisecondsSinceEpoch,
    );
  }

  /// Reads a single chunk directly from disk offset.
  static Future<Uint8List> readChunk(
    RandomAccessFile raf,
    TransferManifest manifest,
    int chunkIndex,
  ) async {
    final offset = chunkIndex * manifest.chunkSize;
    final len = manifest.lengthOfChunk(chunkIndex);
    await raf.setPosition(offset);
    final data = await raf.read(len);
    if (data.length != len) {
      throw FileSystemException(
        'Short read at chunk $chunkIndex (got ${data.length}, expected $len)',
      );
    }
    return data;
  }

  /// Writes a single chunk directly to its final file offset (no reorder buffer in RAM).
  static Future<void> writeChunk(
    RandomAccessFile raf,
    int offset,
    Uint8List data,
  ) async {
    await raf.setPosition(offset);
    await raf.writeFrom(data);
  }

  /// Verifies the completed file's whole-file SHA-256 by streaming in 1 MB slices.
  static Future<bool> verifyWholeFile(File file, String expectedSha256) async {
    if (!await file.exists()) return false;
    final output = _DigestSink();
    final hasher = sha256.startChunkedConversion(output);
    await for (final slice in file.openRead()) {
      hasher.add(slice);
    }
    hasher.close();
    return output.digest.toString() == expectedSha256;
  }

  /// Atomically persists transfer manifest + bitmask so interrupted transfers resume cleanly.
  static Future<void> saveCheckpoint(
    File checkpointFile,
    TransferManifest manifest,
    ChunkBitmask bitmask,
  ) async {
    await checkpointFile.parent.create(recursive: true);
    final tmp = File('${checkpointFile.path}.tmp');
    final payload = jsonEncode({
      'manifest': manifest.toJson(),
      'bitmask': bitmask.toBase64(),
      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
    });
    await tmp.writeAsString(payload, flush: true);
    await tmp.rename(checkpointFile.path);
  }

  static Future<(TransferManifest, ChunkBitmask)?> loadCheckpoint(
    File checkpointFile,
  ) async {
    try {
      if (!await checkpointFile.exists()) return null;
      final map =
          jsonDecode(await checkpointFile.readAsString())
              as Map<String, dynamic>;
      final manifest = TransferManifest.fromJson(
        map['manifest'] as Map<String, dynamic>,
      );
      final bitmask = ChunkBitmask.fromBase64(
        manifest.totalChunks,
        map['bitmask'] as String,
      );
      return (manifest, bitmask);
    } catch (_) {
      return null;
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;
  @override
  void add(Digest data) => _digest = data;
  @override
  void close() {}
}
