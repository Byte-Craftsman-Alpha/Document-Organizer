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
