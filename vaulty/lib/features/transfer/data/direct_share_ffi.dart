import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'chunk_disk_io.dart';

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

/// Optional zero-dependency `dart:ffi` bridge to the compiled `direct_share_core`
/// Rust library. Automatically activates when `libdirect_share_core.so` or
/// `direct_share_core.dll` is bundled alongside the app; otherwise falls back
/// seamlessly to pure Dart.
class DirectShareFfi {
  DirectShareFfi._(this._lib)
    : _protocolVersion = _lib
          ?.lookupFunction<_DsProtocolVersionNative, _DsProtocolVersionDart>(
            'ds_protocol_version',
          ),
      _adaptiveChunkSize = _lib
          ?.lookupFunction<_DsAdaptiveChunkSizeNative, _DsAdaptiveChunkSizeDart>(
            'ds_adaptive_chunk_size',
          );

  final ffi.DynamicLibrary? _lib;
  final _DsProtocolVersionDart? _protocolVersion;
  final _DsAdaptiveChunkSizeDart? _adaptiveChunkSize;

  static DirectShareFfi? _instance;

  static DirectShareFfi get instance => _instance ??= _load();

  bool get isNativeLoaded => _lib != null;

  static DirectShareFfi _load() {
    final candidates = Platform.isAndroid
        ? const ['libdirect_share_core.so']
        : Platform.isLinux
        ? const ['libdirect_share_core.so', './libdirect_share_core.so']
        : Platform.isWindows
        ? const ['direct_share_core.dll']
        : const <String>[];
    for (final name in candidates) {
      try {
        return DirectShareFfi._(ffi.DynamicLibrary.open(name));
      } catch (_) {}
    }
    return DirectShareFfi._(null);
  }

  /// DS1 protocol version reported by Rust core (or `1` in Dart fallback).
  int protocolVersion() => _protocolVersion?.call() ?? 1;

  /// Streaming FNV-1a 64-bit chunk hash (Dart fallback unless raw buffer FFI is enabled).
  String chunkFnv64Hex(Uint8List data) => ChunkDiskIO.fastChunkHash(data);

  /// Adaptive chunk size calculator backed by Rust core when loaded.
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
    if (fileBytes <= 4 * 1024 * 1024) return 256 * 1024;
    if (fileBytes <= 64 * 1024 * 1024) return 1024 * 1024;
    if (fileBytes <= 256 * 1024 * 1024) return 4 * 1024 * 1024;
    return 8 * 1024 * 1024;
  }
}
