import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';

typedef _DsProtocolVersionNative = ffi.Uint8 Function();
typedef _DsProtocolVersionDart = int Function();

typedef _DsAdaptiveChunkSizeNative = ffi.Size Function(
  ffi.Uint64 fileBytes,
  ffi.Uint64 availableRamMb,
  ffi.Double estThroughputMbps,
  ffi.Uint32 activeTransports,
);
typedef _DsAdaptiveChunkSizeDart = int Function(
  int fileBytes,
  int availableRamMb,
  double estThroughputMbps,
  int activeTransports,
);

typedef _DsSelectCompressionNative = ffi.Uint8 Function(
  ffi.Pointer<ffi.Uint8> namePtr,
  ffi.Size nameLen,
  ffi.Uint32 logicalCores,
  ffi.Double estThroughputMbps,
);
typedef _DsSelectCompressionDart = int Function(
  ffi.Pointer<ffi.Uint8> namePtr,
  int nameLen,
  int logicalCores,
  double estThroughputMbps,
);

typedef _DsIsCompressibleNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> ptr,
  ffi.Size len,
);
typedef _DsIsCompressibleDart = int Function(ffi.Pointer<ffi.Uint8> ptr, int len);

typedef _DsLz4CompressNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  ffi.Size inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size outCap,
);
typedef _DsLz4CompressDart = int Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  int inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int outCap,
);

typedef _DsLz4DecompressNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  ffi.Size inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size expectedLen,
);
typedef _DsLz4DecompressDart = int Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  int inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int expectedLen,
);

typedef _DsHashAndLz4CompressNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  ffi.Size inLen,
  ffi.Int32 tryCompress,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size outCap,
  ffi.Pointer<ffi.Uint64> outHash,
);
typedef _DsHashAndLz4CompressDart = int Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  int inLen,
  int tryCompress,
  ffi.Pointer<ffi.Uint8> outPtr,
  int outCap,
  ffi.Pointer<ffi.Uint64> outHash,
);

typedef _DsLz4DecompressAndHashNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  ffi.Size inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size expectedLen,
  ffi.Pointer<ffi.Uint64> outHash,
);
typedef _DsLz4DecompressAndHashDart = int Function(
  ffi.Pointer<ffi.Uint8> inPtr,
  int inLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int expectedLen,
  ffi.Pointer<ffi.Uint64> outHash,
);

typedef _VaultyBufHashNative = ffi.Uint64 Function(
  ffi.Pointer<ffi.Uint8> ptr,
  ffi.Size len,
);
typedef _VaultyBufHashDart = int Function(ffi.Pointer<ffi.Uint8> ptr, int len);

typedef _VaultyVerifyFnv64Native = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> ptr,
  ffi.Size len,
  ffi.Uint64 expectedHash,
);
typedef _VaultyVerifyFnv64Dart = int Function(
  ffi.Pointer<ffi.Uint8> ptr,
  int len,
  int expectedHash,
);

typedef _VaultyHashFileChunksNative = ffi.Int64 Function(
  ffi.Pointer<Utf8> pathPtr,
  ffi.Size chunkSize,
  ffi.Pointer<ffi.Uint64> outHashes,
  ffi.Size maxChunks,
);
typedef _VaultyHashFileChunksDart = int Function(
  ffi.Pointer<Utf8> pathPtr,
  int chunkSize,
  ffi.Pointer<ffi.Uint64> outHashes,
  int maxChunks,
);

typedef _VaultyReconstructChunkNative = ffi.Int32 Function(
  ffi.Pointer<Utf8> destPathPtr,
  ffi.Uint64 offset,
  ffi.Pointer<ffi.Uint8> dataPtr,
  ffi.Size dataLen,
);
typedef _VaultyReconstructChunkDart = int Function(
  ffi.Pointer<Utf8> destPathPtr,
  int offset,
  ffi.Pointer<ffi.Uint8> dataPtr,
  int dataLen,
);

typedef _VaultySha256Native = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> dataPtr,
  ffi.Size dataLen,
  ffi.Pointer<ffi.Uint8> outDigestPtr,
);
typedef _VaultySha256Dart = int Function(
  ffi.Pointer<ffi.Uint8> dataPtr,
  int dataLen,
  ffi.Pointer<ffi.Uint8> outDigestPtr,
);

typedef _VaultyAes256GcmSealNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  ffi.Size aadLen,
  ffi.Pointer<ffi.Uint8> ptPtr,
  ffi.Size ptLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size outCap,
);
typedef _VaultyAes256GcmSealDart = int Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  int aadLen,
  ffi.Pointer<ffi.Uint8> ptPtr,
  int ptLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int outCap,
);

typedef _VaultyAes256GcmSealPartsNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  ffi.Size aadLen,
  ffi.Pointer<ffi.Uint8> prefixPtr,
  ffi.Size prefixLen,
  ffi.Pointer<ffi.Uint8> bodyPtr,
  ffi.Size bodyLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size outCap,
);
typedef _VaultyAes256GcmSealPartsDart = int Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  int aadLen,
  ffi.Pointer<ffi.Uint8> prefixPtr,
  int prefixLen,
  ffi.Pointer<ffi.Uint8> bodyPtr,
  int bodyLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int outCap,
);

typedef _VaultyAes256GcmOpenNative = ffi.Int64 Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  ffi.Size aadLen,
  ffi.Pointer<ffi.Uint8> ctTagPtr,
  ffi.Size ctTagLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  ffi.Size outCap,
);
typedef _VaultyAes256GcmOpenDart = int Function(
  ffi.Pointer<ffi.Uint8> keyPtr,
  ffi.Pointer<ffi.Uint8> noncePtr,
  ffi.Pointer<ffi.Uint8> aadPtr,
  int aadLen,
  ffi.Pointer<ffi.Uint8> ctTagPtr,
  int ctTagLen,
  ffi.Pointer<ffi.Uint8> outPtr,
  int outCap,
);

/// Pure-Dart `dart:ffi` bridge (CLI AOT & Flutter safe — zero Flutter imports)
/// to Vaulty's compiled Rust background libraries:
/// - `direct_share_core` (protocol, adaptive chunking, entropy probe, pure-Rust LZ4 codec, fused hash+compress/decompress)
/// - `vaulty_rust_chunker` (wire-compatible fast hash, FNV-1a 64-bit, streaming file chunker, zero-copy reconstruction)
///
/// Reuses isolate-local native scratch buffers to eliminate per-chunk `malloc`/`free` overhead.
class DirectShareFfi {
  DirectShareFfi._(this._coreLib, this._chunkerLib)
    : _protocolVersion = _coreLib?.providesSymbol('ds_protocol_version') == true
          ? _coreLib!.lookupFunction<_DsProtocolVersionNative, _DsProtocolVersionDart>(
              'ds_protocol_version',
            )
          : null,
      _adaptiveChunkSize = _coreLib?.providesSymbol('ds_adaptive_chunk_size') == true
          ? _coreLib!.lookupFunction<_DsAdaptiveChunkSizeNative, _DsAdaptiveChunkSizeDart>(
              'ds_adaptive_chunk_size',
            )
          : null,
      _selectCompression = _coreLib?.providesSymbol('ds_select_compression') == true
          ? _coreLib!.lookupFunction<_DsSelectCompressionNative, _DsSelectCompressionDart>(
              'ds_select_compression',
            )
          : null,
      _isCompressible = _coreLib?.providesSymbol('ds_is_compressible_sample') == true
          ? _coreLib!.lookupFunction<_DsIsCompressibleNative, _DsIsCompressibleDart>(
              'ds_is_compressible_sample',
            )
          : null,
      _lz4Compress = _coreLib?.providesSymbol('ds_lz4_compress') == true
          ? _coreLib!.lookupFunction<_DsLz4CompressNative, _DsLz4CompressDart>(
              'ds_lz4_compress',
            )
          : null,
      _lz4Decompress = _coreLib?.providesSymbol('ds_lz4_decompress') == true
          ? _coreLib!.lookupFunction<_DsLz4DecompressNative, _DsLz4DecompressDart>(
              'ds_lz4_decompress',
            )
          : null,
      _hashAndLz4Compress = _coreLib?.providesSymbol('ds_hash_and_lz4_compress') == true
          ? _coreLib!.lookupFunction<_DsHashAndLz4CompressNative, _DsHashAndLz4CompressDart>(
              'ds_hash_and_lz4_compress',
            )
          : null,
      _lz4DecompressAndHash = _coreLib?.providesSymbol('ds_lz4_decompress_and_hash') == true
          ? _coreLib!.lookupFunction<_DsLz4DecompressAndHashNative, _DsLz4DecompressAndHashDart>(
              'ds_lz4_decompress_and_hash',
            )
          : null,
      _coreFnv64 = _coreLib?.providesSymbol('ds_chunk_fnv64') == true
          ? _coreLib!.lookupFunction<_VaultyBufHashNative, _VaultyBufHashDart>(
              'ds_chunk_fnv64',
            )
          : null,
      _fastChunkHash = _chunkerLib?.providesSymbol('vaulty_fast_chunk_hash') == true
          ? _chunkerLib!.lookupFunction<_VaultyBufHashNative, _VaultyBufHashDart>(
              'vaulty_fast_chunk_hash',
            )
          : null,
      _fnv64 = _chunkerLib?.providesSymbol('vaulty_fnv64') == true
          ? _chunkerLib!.lookupFunction<_VaultyBufHashNative, _VaultyBufHashDart>(
              'vaulty_fnv64',
            )
          : null,
      _verifyFnv64 = _chunkerLib?.providesSymbol('vaulty_verify_chunk_fnv64') == true
          ? _chunkerLib!.lookupFunction<_VaultyVerifyFnv64Native, _VaultyVerifyFnv64Dart>(
              'vaulty_verify_chunk_fnv64',
            )
          : null,
      _hashFileChunks = _chunkerLib?.providesSymbol('vaulty_hash_file_chunks') == true
          ? _chunkerLib!.lookupFunction<_VaultyHashFileChunksNative, _VaultyHashFileChunksDart>(
              'vaulty_hash_file_chunks',
            )
          : null,
      _reconstructChunk = _chunkerLib?.providesSymbol('vaulty_reconstruct_chunk') == true
          ? _chunkerLib!.lookupFunction<_VaultyReconstructChunkNative, _VaultyReconstructChunkDart>(
              'vaulty_reconstruct_chunk',
            )
          : null,
      _sha256 = _chunkerLib?.providesSymbol('vaulty_sha256') == true
          ? _chunkerLib!.lookupFunction<_VaultySha256Native, _VaultySha256Dart>(
              'vaulty_sha256',
            )
          : null,
      _aesSeal = _chunkerLib?.providesSymbol('vaulty_aes256_gcm_seal') == true
          ? _chunkerLib!.lookupFunction<_VaultyAes256GcmSealNative, _VaultyAes256GcmSealDart>(
              'vaulty_aes256_gcm_seal',
            )
          : null,
      _aesSealParts = _chunkerLib?.providesSymbol('vaulty_aes256_gcm_seal_parts') == true
          ? _chunkerLib!.lookupFunction<_VaultyAes256GcmSealPartsNative, _VaultyAes256GcmSealPartsDart>(
              'vaulty_aes256_gcm_seal_parts',
            )
          : null,
      _aesOpen = _chunkerLib?.providesSymbol('vaulty_aes256_gcm_open') == true
          ? _chunkerLib!.lookupFunction<_VaultyAes256GcmOpenNative, _VaultyAes256GcmOpenDart>(
              'vaulty_aes256_gcm_open',
            )
          : null;

  final ffi.DynamicLibrary? _coreLib;
  final ffi.DynamicLibrary? _chunkerLib;

  final _DsProtocolVersionDart? _protocolVersion;
  final _DsAdaptiveChunkSizeDart? _adaptiveChunkSize;
  final _DsSelectCompressionDart? _selectCompression;
  final _DsIsCompressibleDart? _isCompressible;
  final _DsLz4CompressDart? _lz4Compress;
  final _DsLz4DecompressDart? _lz4Decompress;
  final _DsHashAndLz4CompressDart? _hashAndLz4Compress;
  final _DsLz4DecompressAndHashDart? _lz4DecompressAndHash;
  final _VaultyBufHashDart? _coreFnv64;

  final _VaultyBufHashDart? _fastChunkHash;
  final _VaultyBufHashDart? _fnv64;
  final _VaultyVerifyFnv64Dart? _verifyFnv64;
  final _VaultyHashFileChunksDart? _hashFileChunks;
  final _VaultyReconstructChunkDart? _reconstructChunk;
  final _VaultySha256Dart? _sha256;
  final _VaultyAes256GcmSealDart? _aesSeal;
  final _VaultyAes256GcmSealPartsDart? _aesSealParts;
  final _VaultyAes256GcmOpenDart? _aesOpen;

  // Reusable native scratch buffers (Dart isolates are single-threaded, so zero locking).
  ffi.Pointer<ffi.Uint8> _inBuf = ffi.nullptr;
  int _inCap = 0;
  ffi.Pointer<ffi.Uint8> _outBuf = ffi.nullptr;
  int _outCap = 0;
  ffi.Pointer<ffi.Uint8> _prefixBuf = ffi.nullptr;
  int _prefixCap = 0;
  final ffi.Pointer<ffi.Uint8> _keyBuf = malloc.allocate<ffi.Uint8>(32);
  final ffi.Pointer<ffi.Uint8> _nonceBuf = malloc.allocate<ffi.Uint8>(12);
  final ffi.Pointer<ffi.Uint8> _aadBuf = malloc.allocate<ffi.Uint8>(16);
  final ffi.Pointer<ffi.Uint8> _digestBuf = malloc.allocate<ffi.Uint8>(32);
  final ffi.Pointer<ffi.Uint64> _hashOut = malloc.allocate<ffi.Uint64>(
    ffi.sizeOf<ffi.Uint64>(),
  );

  ffi.Pointer<ffi.Uint8> _ensurePrefix(int need) {
    if (_prefixCap < need) {
      if (_prefixBuf != ffi.nullptr) malloc.free(_prefixBuf);
      _prefixCap = need < 256 ? 256 : need;
      _prefixBuf = malloc.allocate<ffi.Uint8>(_prefixCap);
    }
    return _prefixBuf;
  }

  ffi.Pointer<ffi.Uint8> _ensureIn(int need) {
    if (_inCap < need) {
      if (_inBuf != ffi.nullptr) malloc.free(_inBuf);
      _inCap = need < 256 * 1024 ? 256 * 1024 : need;
      _inBuf = malloc.allocate<ffi.Uint8>(_inCap);
    }
    return _inBuf;
  }

  ffi.Pointer<ffi.Uint8> _ensureOut(int need) {
    if (_outCap < need) {
      if (_outBuf != ffi.nullptr) malloc.free(_outBuf);
      _outCap = need < 256 * 1024 ? 256 * 1024 : need;
      _outBuf = malloc.allocate<ffi.Uint8>(_outCap);
    }
    return _outBuf;
  }

  static String _formatPackedHash(int packed) {
    final h1 = (packed >>> 32) & 0xFFFFFFFF;
    final h2 = packed & 0xFFFFFFFF;
    return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
  }

  static DirectShareFfi? _instance;

  static DirectShareFfi get instance => _instance ??= _load();

  bool get isNativeLoaded => _coreLib != null;
  bool get isChunkerLoaded => _chunkerLib != null;
  bool get hasLz4 => _hashAndLz4Compress != null && _lz4DecompressAndHash != null;
  bool get hasAesGcm => _aesSeal != null && _aesOpen != null;
  bool get hasSha256 => _sha256 != null;
  bool get isFullyAccelerated => isNativeLoaded && isChunkerLoaded;

  static List<String> _candidates(String baseName) {
    if (Platform.isAndroid) {
      return ['lib$baseName.so'];
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final cwd = Directory.current.path;
    if (Platform.isLinux) {
      return [
        '$exeDir/lib/lib$baseName.so',
        '$exeDir/lib$baseName.so',
        '$cwd/native/linux/lib$baseName.so',
        '$cwd/vaulty/native/linux/lib$baseName.so',
        'lib$baseName.so',
        './lib$baseName.so',
      ];
    }
    if (Platform.isWindows) {
      return [
        '$exeDir\\$baseName.dll',
        '$exeDir\\lib\\$baseName.dll',
        '$cwd\\native\\windows\\$baseName.dll',
        '$cwd\\vaulty\\native\\windows\\$baseName.dll',
        '$baseName.dll',
      ];
    }
    return const <String>[];
  }

  static ffi.DynamicLibrary? _tryOpen(String baseName) {
    for (final path in _candidates(baseName)) {
      try {
        return ffi.DynamicLibrary.open(path);
      } catch (_) {}
    }
    return null;
  }

  static DirectShareFfi _load() {
    final core = _tryOpen('direct_share_core');
    final chunker = _tryOpen('vaulty_rust_chunker');
    return DirectShareFfi._(core, chunker);
  }

  int protocolVersion() => _protocolVersion?.call() ?? 1;

  int adaptiveChunkSize({
    required int fileBytes,
    int availableRamMb = 1024,
    double estThroughputMbps = 25.0,
    int activeTransports = 1,
  }) {
    final fn = _adaptiveChunkSize;
    if (fn != null) {
      return fn(fileBytes, availableRamMb, estThroughputMbps, activeTransports);
    }
    int base;
    if (fileBytes <= 4 * 1024 * 1024) {
      base = 256 * 1024;
    } else if (fileBytes <= 64 * 1024 * 1024) {
      base = 1024 * 1024;
    } else if (fileBytes <= 256 * 1024 * 1024) {
      base = 4 * 1024 * 1024;
    } else {
      base = 8 * 1024 * 1024;
    }
    return availableRamMb < 1024 && base > 1024 * 1024 ? 1024 * 1024 : base;
  }

  /// Compression selector backed by Rust `direct_share_core`:
  /// returns `0 = None`, `1 = Lz4`, `2 = Zstd/Zlib`.
  int selectCompressionMode({
    required String fileName,
    int logicalCores = 4,
    double estThroughputMbps = 25.0,
  }) {
    final fn = _selectCompression;
    if (fn != null) {
      final bytes = utf8.encode(fileName);
    if (bytes.isEmpty) return 0;
    final ptr = _ensureIn(bytes.length);
    ptr.asTypedList(bytes.length).setRange(0, bytes.length, bytes);
    return fn(ptr, bytes.length, logicalCores, estThroughputMbps);
    }
    return estThroughputMbps >= 220.0 ? 0 : (estThroughputMbps >= 25.0 ? 1 : 2);
  }

  /// Fast sampled entropy compressibility probe (~2-5 us in Rust).
  bool? tryIsCompressibleSample(Uint8List data) {
    final fn = _isCompressible;
    if (fn == null) return null;
    if (data.length < 256) return false;
    final ptr = _ensureIn(data.length);
    ptr.asTypedList(data.length).setRange(0, data.length, data);
    return fn(ptr, data.length) == 1;
  }

  /// Single-crossing Rust fast hash + entropy probe + LZ4 block compression.
  /// Returns `(hash16Hex, compressedBytesOrNull)` — `compressedBytesOrNull` is `null`
  /// when raw bytes should be sent (high entropy, skipped, or <6% savings).
  (String hash16, Uint8List? lz4Bytes)? tryHashAndLz4Compress(
    Uint8List data, {
    required bool tryCompress,
  }) {
    final fn = _hashAndLz4Compress;
    if (fn == null) return null;
    if (data.isEmpty) {
      return ('811c9dc5cbf29ce4', null);
    }
    final inPtr = _ensureIn(data.length);
    inPtr.asTypedList(data.length).setRange(0, data.length, data);
    final outPtr = tryCompress ? _ensureOut(data.length) : ffi.nullptr;
    final outLen = fn(
      inPtr,
      data.length,
      tryCompress ? 1 : 0,
      outPtr,
      tryCompress ? data.length : 0,
      _hashOut,
    );
    if (outLen < 0) return null;
    final hash16 = _formatPackedHash(_hashOut.value);
    if (outLen == 0) return (hash16, null);
    return (hash16, Uint8List.fromList(outPtr.asTypedList(outLen)));
  }

  /// Single-crossing Rust LZ4 block decompression + wire-compatible fast hash verification.
  (Uint8List bytes, String hash16)? tryLz4DecompressAndHash(
    Uint8List compressed,
    int expectedLen,
  ) {
    final fn = _lz4DecompressAndHash;
    if (fn == null || expectedLen <= 0) return null;
    final inPtr = _ensureIn(compressed.length);
    inPtr.asTypedList(compressed.length).setRange(0, compressed.length, compressed);
    final outPtr = _ensureOut(expectedLen);
    final n = fn(inPtr, compressed.length, outPtr, expectedLen, _hashOut);
    if (n != expectedLen) return null;
    return (
      Uint8List.fromList(outPtr.asTypedList(expectedLen)),
      _formatPackedHash(_hashOut.value),
    );
  }

  Uint8List? tryLz4Compress(Uint8List data) {
    final fn = _lz4Compress;
    if (fn == null || data.isEmpty) return null;
    final inPtr = _ensureIn(data.length);
    inPtr.asTypedList(data.length).setRange(0, data.length, data);
    final outPtr = _ensureOut(data.length);
    final n = fn(inPtr, data.length, outPtr, data.length);
    if (n <= 0) return null;
    return Uint8List.fromList(outPtr.asTypedList(n));
  }

  Uint8List? tryLz4Decompress(Uint8List compressed, int expectedLen) {
    final fn = _lz4Decompress;
    if (fn == null || expectedLen <= 0) return null;
    final inPtr = _ensureIn(compressed.length);
    inPtr.asTypedList(compressed.length).setRange(0, compressed.length, compressed);
    final outPtr = _ensureOut(expectedLen);
    final n = fn(inPtr, compressed.length, outPtr, expectedLen);
    if (n != expectedLen) return null;
    return Uint8List.fromList(outPtr.asTypedList(expectedLen));
  }

  String? tryFastChunkHashHex(Uint8List data) {
    final fn = _fastChunkHash;
    if (fn == null) return null;
    if (data.isEmpty) return '811c9dc5cbf29ce4';
    final ptr = _ensureIn(data.length);
    ptr.asTypedList(data.length).setRange(0, data.length, data);
    return _formatPackedHash(fn(ptr, data.length));
  }

  int? tryFnv64(Uint8List data) {
    final fn = _fnv64 ?? _coreFnv64;
    if (fn == null) return null;
    if (data.isEmpty) return fn(ffi.nullptr, 0);
    final ptr = _ensureIn(data.length);
    ptr.asTypedList(data.length).setRange(0, data.length, data);
    return fn(ptr, data.length);
  }

  bool? tryVerifyFnv64(Uint8List data, int expectedHash) {
    final fn = _verifyFnv64;
    if (fn == null) return null;
    if (data.isEmpty) return fn(ffi.nullptr, 0, expectedHash) == 1;
    final ptr = _ensureIn(data.length);
    ptr.asTypedList(data.length).setRange(0, data.length, data);
    return fn(ptr, data.length, expectedHash) == 1;
  }

  List<int>? tryHashFileChunks({
    required String path,
    required int chunkSize,
    required int maxChunks,
  }) {
    final fn = _hashFileChunks;
    if (fn == null || maxChunks <= 0 || chunkSize <= 0) return null;
    final pathPtr = path.toNativeUtf8();
    final outPtr = malloc.allocate<ffi.Uint64>(
      maxChunks * ffi.sizeOf<ffi.Uint64>(),
    );
    try {
      final count = fn(pathPtr, chunkSize, outPtr, maxChunks);
      if (count < 0) return null;
      return List<int>.generate(count, (i) => outPtr[i]);
    } finally {
      malloc.free(pathPtr);
      malloc.free(outPtr);
    }
  }

  bool tryReconstructChunk({
    required String destPath,
    required int offset,
    required Uint8List data,
  }) {
    final fn = _reconstructChunk;
    if (fn == null) return false;
    final pathPtr = destPath.toNativeUtf8();
    final dataPtr = data.isEmpty ? ffi.nullptr.cast<ffi.Uint8>() : _ensureIn(data.length);
    try {
      if (data.isNotEmpty) {
        dataPtr.asTypedList(data.length).setRange(0, data.length, data);
      }
      return fn(pathPtr, offset, dataPtr, data.length) == 0;
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Hardware-accelerated SHA-256 hex digest via Rust `sha2` (runtime SHA-NI on x86_64).
  String? trySha256Hex(Uint8List data) {
    final fn = _sha256;
    if (fn == null) return null;
    final inPtr = data.isEmpty ? ffi.nullptr.cast<ffi.Uint8>() : _ensureIn(data.length);
    if (data.isNotEmpty) {
      inPtr.asTypedList(data.length).setRange(0, data.length, data);
    }
    if (fn(inPtr, data.length, _digestBuf) != 0) return null;
    final bytes = _digestBuf.asTypedList(32);
    final sb = StringBuffer();
    for (var i = 0; i < 32; i++) {
      sb.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  /// Hardware-accelerated AES-256-GCM seal (`ciphertext || 16B tag`).
  Uint8List? tryAes256GcmSeal({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List plaintext,
  }) {
    final fn = _aesSeal;
    if (fn == null || key.length != 32 || nonce.length != 12) return null;
    _keyBuf.asTypedList(32).setRange(0, 32, key);
    _nonceBuf.asTypedList(12).setRange(0, 12, nonce);
    _aadBuf[0] = frameTypeCode & 0xFF;
    final inPtr = plaintext.isEmpty ? ffi.nullptr.cast<ffi.Uint8>() : _ensureIn(plaintext.length);
    if (plaintext.isNotEmpty) {
      inPtr.asTypedList(plaintext.length).setRange(0, plaintext.length, plaintext);
    }
    final outCap = plaintext.length + 16;
    final outPtr = _ensureOut(outCap);
    final n = fn(_keyBuf, _nonceBuf, _aadBuf, 1, inPtr, plaintext.length, outPtr, outCap);
    if (n != outCap) return null;
    return Uint8List.fromList(outPtr.asTypedList(outCap));
  }

  /// Zero-copy scatter AES-256-GCM seal of `prefix || body` (`ciphertext || 16B tag`).
  Uint8List? tryAes256GcmSealParts({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List prefix,
    required Uint8List body,
  }) {
    final fn = _aesSealParts;
    if (fn == null || key.length != 32 || nonce.length != 12) return null;
    _keyBuf.asTypedList(32).setRange(0, 32, key);
    _nonceBuf.asTypedList(12).setRange(0, 12, nonce);
    _aadBuf[0] = frameTypeCode & 0xFF;
    final pPtr = prefix.isEmpty ? ffi.nullptr.cast<ffi.Uint8>() : _ensurePrefix(prefix.length);
    if (prefix.isNotEmpty) {
      pPtr.asTypedList(prefix.length).setRange(0, prefix.length, prefix);
    }
    final bPtr = body.isEmpty ? ffi.nullptr.cast<ffi.Uint8>() : _ensureIn(body.length);
    if (body.isNotEmpty) {
      bPtr.asTypedList(body.length).setRange(0, body.length, body);
    }
    final outCap = prefix.length + body.length + 16;
    final outPtr = _ensureOut(outCap);
    final n = fn(
      _keyBuf,
      _nonceBuf,
      _aadBuf,
      1,
      pPtr,
      prefix.length,
      bPtr,
      body.length,
      outPtr,
      outCap,
    );
    if (n != outCap) return null;
    return Uint8List.fromList(outPtr.asTypedList(outCap));
  }

  /// Hardware-accelerated AES-256-GCM open (`plaintext`, or `null` if unavailable,
  /// throws [FormatException] on authentication tag mismatch!).
  Uint8List? tryAes256GcmOpen({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List ciphertextWithTag,
  }) {
    final fn = _aesOpen;
    if (fn == null || key.length != 32 || nonce.length != 12) return null;
    if (ciphertextWithTag.length < 16) {
      throw const FormatException('Ciphertext shorter than GCM tag');
    }
    _keyBuf.asTypedList(32).setRange(0, 32, key);
    _nonceBuf.asTypedList(12).setRange(0, 12, nonce);
    _aadBuf[0] = frameTypeCode & 0xFF;
    final inPtr = _ensureIn(ciphertextWithTag.length);
    inPtr.asTypedList(ciphertextWithTag.length).setRange(
      0,
      ciphertextWithTag.length,
      ciphertextWithTag,
    );
    final ptLen = ciphertextWithTag.length - 16;
    final outPtr = ptLen == 0 ? ffi.nullptr.cast<ffi.Uint8>() : _ensureOut(ptLen);
    final n = fn(
      _keyBuf,
      _nonceBuf,
      _aadBuf,
      1,
      inPtr,
      ciphertextWithTag.length,
      outPtr,
      ptLen,
    );
    if (n == -2) {
      throw const FormatException('AES-256-GCM authentication tag mismatch');
    }
    if (n != ptLen) return null;
    if (ptLen == 0) return Uint8List(0);
    return Uint8List.fromList(outPtr.asTypedList(ptLen));
  }
}
