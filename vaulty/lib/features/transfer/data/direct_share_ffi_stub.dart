import 'dart:typed_data';

/// Web-safe stub for `DirectShareFfi` (where `dart:ffi` is unavailable).
class DirectShareFfi {
  DirectShareFfi._();

  static final DirectShareFfi instance = DirectShareFfi._();

  bool get isNativeLoaded => false;
  bool get isChunkerLoaded => false;
  bool get isFullyAccelerated => false;

  int protocolVersion() => 1;

  int adaptiveChunkSize({
    required int fileBytes,
    int availableRamMb = 1024,
    double estThroughputMbps = 25.0,
    int activeTransports = 1,
  }) {
    if (fileBytes <= 4 * 1024 * 1024) return 256 * 1024;
    if (fileBytes <= 64 * 1024 * 1024) return 1024 * 1024;
    if (fileBytes <= 256 * 1024 * 1024) return 4 * 1024 * 1024;
    return 8 * 1024 * 1024;
  }

  int selectCompressionMode({
    required String fileName,
    int logicalCores = 4,
    double estThroughputMbps = 25.0,
  }) => 1;

  String? tryFastChunkHashHex(Uint8List data) => null;
  int? tryFnv64(Uint8List data) => null;
  bool? tryVerifyFnv64(Uint8List data, int expectedHash) => null;
  List<int>? tryHashFileChunks({
    required String path,
    required int chunkSize,
    required int maxChunks,
  }) => null;
  bool tryReconstructChunk({
    required String destPath,
    required int offset,
    required Uint8List data,
  }) => false;
}
