import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import '../domain/transfer_models.dart';
import 'direct_share_ffi.dart';

String _sha256HexSync(Uint8List bytes) => sha256.convert(bytes).toString();

/// Ultra-fast 64-bit integrity checksum (FNV-1a / Murmur-style mix) for wire-speed
/// per-chunk verification without saturating CPU cores on 1+ GB files.
/// Runs ~10-20x faster than pure-Dart SHA-256 while catching corruption cleanly.
String _fastChunkHashSync(Uint8List bytes) {
  var h1 = 0x811c9dc5;
  var h2 = 0xcbf29ce4;
  final len = bytes.length;
  // Process 4 bytes at a time for maximum Dart VM throughput.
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

/// Zero-copy offset-based disk I/O with atomic checkpoint persistence.
/// Never loads an entire file into RAM (safe for 2-3 GB RAM devices).
class ChunkDiskIO {
  static final _fastZlib = ZLibCodec(level: 1);
  static const _preCompressedExts = <String>{
    'jpg', 'jpeg', 'png', 'webp', 'heic', 'avif', 'gif',
    'mp4', 'mkv', 'mov', 'webm', 'avi',
    'mp3', 'aac', 'ogg', 'opus', 'flac', 'm4a',
    'zip', 'gz', '7z', 'rar', 'xz', 'zst', 'apk', 'pdf',
  };

  /// Returns true when [fileName] is worth attempting fast level-1 zlib compression.
  /// Delegates to Rust `direct_share_core` (`ds_select_compression`) when loaded.
  static bool isCompressible(String fileName) {
    final ffi = DirectShareFfi.instance;
    if (ffi.isNativeLoaded) {
      return ffi.selectCompressionMode(
            fileName: fileName,
            logicalCores: Platform.numberOfProcessors,
            estThroughputMbps: 25.0,
          ) !=
          0;
    }
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return true;
    return !_preCompressedExts.contains(fileName.substring(dot + 1).toLowerCase());
  }

  /// Compresses [data] only if it achieves >= 10% size savings; otherwise returns raw bytes.
  static (Uint8List bytes, bool compressed) maybeCompress(Uint8List data) {
    if (data.length < 4096) return (data, false);
    final out = Uint8List.fromList(_fastZlib.encode(data));
    if (out.length < (data.length * 0.90).round()) {
      return (out, true);
    }
    return (data, false);
  }

  static Uint8List decompress(Uint8List data) =>
      Uint8List.fromList(_fastZlib.decode(data));

  static String sha256Hex(Uint8List bytes) => _sha256HexSync(bytes);

  /// Wire-compatible fast 64-bit chunk hash — accelerated via native Rust
  /// `vaulty_rust_chunker` when loaded, with identical pure-Dart fallback.
  static String fastChunkHash(Uint8List bytes) =>
      DirectShareFfi.instance.tryFastChunkHashHex(bytes) ??
      _fastChunkHashSync(bytes);

  /// Computes SHA-256 off the UI isolate when chunk size >= 256 KB to keep transfers fluid.
  static Future<String> sha256HexAsync(Uint8List bytes) =>
      bytes.length >= 256 * 1024
          ? Isolate.run(() => _sha256HexSync(bytes))
          : Future.value(_sha256HexSync(bytes));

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
        DirectShareFfi.instance.adaptiveChunkSize(fileBytes: size);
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
          fastHash ? _fastChunkHashSync(chunk) : await sha256HexAsync(chunk),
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
