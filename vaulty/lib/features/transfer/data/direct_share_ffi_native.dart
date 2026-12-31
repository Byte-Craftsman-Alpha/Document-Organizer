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

/// Pure-Dart `dart:ffi` bridge (CLI AOT & Flutter safe — zero Flutter imports)
/// to Vaulty's compiled Rust background libraries:
/// - `direct_share_core` (`ds_protocol_version`, `ds_adaptive_chunk_size`, `ds_select_compression`, `ds_chunk_fnv64`)
/// - `vaulty_rust_chunker` (`vaulty_fast_chunk_hash`, `vaulty_fnv64`, `vaulty_verify_chunk_fnv64`, `vaulty_hash_file_chunks`, `vaulty_reconstruct_chunk`)
///
/// Automatically activates whenever the `.so` / `.dll` libraries are bundled
/// beside the app executable (or in `native/linux` / `native/windows`), and
/// gracefully falls back to pure Dart otherwise.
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
          : null;

  final ffi.DynamicLibrary? _coreLib;
  final ffi.DynamicLibrary? _chunkerLib;

  final _DsProtocolVersionDart? _protocolVersion;
  final _DsAdaptiveChunkSizeDart? _adaptiveChunkSize;
  final _DsSelectCompressionDart? _selectCompression;
  final _VaultyBufHashDart? _coreFnv64;

  final _VaultyBufHashDart? _fastChunkHash;
  final _VaultyBufHashDart? _fnv64;
  final _VaultyVerifyFnv64Dart? _verifyFnv64;
  final _VaultyHashFileChunksDart? _hashFileChunks;
  final _VaultyReconstructChunkDart? _reconstructChunk;

  static DirectShareFfi? _instance;

  static DirectShareFfi get instance => _instance ??= _load();

  /// True when `direct_share_core` native Rust library is loaded.
  bool get isNativeLoaded => _coreLib != null;

  /// True when `vaulty_rust_chunker` native Rust library is loaded.
  bool get isChunkerLoaded => _chunkerLib != null;

  /// True when both Rust background libraries are active.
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

  /// DS1 protocol version reported by Rust core (or `1` in Dart fallback).
  int protocolVersion() => _protocolVersion?.call() ?? 1;

  /// Adaptive chunk size calculator backed by Rust `direct_share_core`.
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
  /// returns `0 = None`, `1 = Lz4/Fast`, `2 = Zstd/Max`.
  int selectCompressionMode({
    required String fileName,
    int logicalCores = 4,
    double estThroughputMbps = 25.0,
  }) {
    final fn = _selectCompression;
    if (fn != null) {
      final bytes = utf8.encode(fileName);
      final ptr = malloc.allocate<ffi.Uint8>(bytes.length);
      try {
        ptr.asTypedList(bytes.length).setAll(0, bytes);
        return fn(ptr, bytes.length, logicalCores, estThroughputMbps);
      } finally {
        malloc.free(ptr);
      }
    }
    return 1;
  }

  /// Computes Vaulty's exact wire-compatible 64-bit fast chunk hash (16 hex chars)
  /// using native Rust `vaulty_fast_chunk_hash` when loaded; returns `null` if unavailable.
  String? tryFastChunkHashHex(Uint8List data) {
    final fn = _fastChunkHash;
    if (fn == null) return null;
    if (data.isEmpty) {
      return '811c9dc5cbf29ce4';
    }
    final ptr = malloc.allocate<ffi.Uint8>(data.length);
    try {
      ptr.asTypedList(data.length).setAll(0, data);
      final packed = fn(ptr, data.length);
      final h1 = (packed >>> 32) & 0xFFFFFFFF;
      final h2 = packed & 0xFFFFFFFF;
      return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
    } finally {
      malloc.free(ptr);
    }
  }

  /// Computes FNV-1a 64-bit hash via native Rust (`vaulty_rust_chunker` or `direct_share_core`).
  /// Returns `null` if neither native library is loaded.
  int? tryFnv64(Uint8List data) {
    final fn = _fnv64 ?? _coreFnv64;
    if (fn == null) return null;
    if (data.isEmpty) return fn(ffi.nullptr, 0);
    final ptr = malloc.allocate<ffi.Uint8>(data.length);
    try {
      ptr.asTypedList(data.length).setAll(0, data);
      return fn(ptr, data.length);
    } finally {
      malloc.free(ptr);
    }
  }

  /// Verifies FNV-1a 64-bit checksum in Rust. Returns `null` when native chunker is unavailable.
  bool? tryVerifyFnv64(Uint8List data, int expectedHash) {
    final fn = _verifyFnv64;
    if (fn == null) return null;
    if (data.isEmpty) return fn(ffi.nullptr, 0, expectedHash) == 1;
    final ptr = malloc.allocate<ffi.Uint8>(data.length);
    try {
      ptr.asTypedList(data.length).setAll(0, data);
      return fn(ptr, data.length, expectedHash) == 1;
    } finally {
      malloc.free(ptr);
    }
  }

  /// Streams a file directly in native Rust with a fixed 256 KB buffer and returns
  /// each chunk's FNV-1a 64-bit hash. Returns `null` if native chunker isn't loaded or fails.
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

  /// Zero-copy offset write directly from native Rust. Returns `true` on success,
  /// `false` if native library is unavailable or failed (caller should fall back to Dart).
  bool tryReconstructChunk({
    required String destPath,
    required int offset,
    required Uint8List data,
  }) {
    final fn = _reconstructChunk;
    if (fn == null) return false;
    final pathPtr = destPath.toNativeUtf8();
    final dataPtr = data.isEmpty
        ? ffi.nullptr.cast<ffi.Uint8>()
        : malloc.allocate<ffi.Uint8>(data.length);
    try {
      if (data.isNotEmpty) {
        dataPtr.asTypedList(data.length).setAll(0, data);
      }
      return fn(pathPtr, offset, dataPtr, data.length) == 0;
    } finally {
      malloc.free(pathPtr);
      if (data.isNotEmpty) malloc.free(dataPtr);
    }
  }
}
