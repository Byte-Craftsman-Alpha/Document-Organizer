import 'dart:typed_data';

class DpStats {
  const DpStats({
    required this.state,
    required this.bytesDone,
    required this.chunksDone,
    required this.wireBytes,
    required this.compressedChunks,
    required this.rawChunks,
    required this.retries,
    required this.errorCode,
    this.hedges = 0,
  });

  static const int stateRunning = 0;
  static const int statePaused = 1;
  static const int stateCompleted = 2;
  static const int stateCancelled = 3;
  static const int stateFailed = 4;

  final int state;
  final int bytesDone;
  final int chunksDone;
  final int wireBytes;
  final int compressedChunks;
  final int rawChunks;
  final int retries;
  final int errorCode;
  final int hedges;
}

class DeltaStats {
  const DeltaStats({
    required this.totalChunks,
    required this.reusedChunks,
    required this.literalChunks,
    required this.srcBytes,
    required this.reusedBytes,
    required this.patchBytes,
  });

  final int totalChunks;
  final int reusedChunks;
  final int literalChunks;
  final int srcBytes;
  final int reusedBytes;
  final int patchBytes;

  double get reusedFraction => srcBytes == 0 ? 0.0 : reusedBytes / srcBytes;
  double get compressionRatio => patchBytes == 0 ? 0.0 : srcBytes / patchBytes;
}

/// Web-safe stub for `DirectShareFfi` (where `dart:ffi` is unavailable).
class DirectShareFfi {
  DirectShareFfi._();

  static final DirectShareFfi instance = DirectShareFfi._();

  bool get isNativeLoaded => false;
  bool get isChunkerLoaded => false;
  bool get hasLz4 => false;
  bool get hasAesGcm => false;
  bool get hasSha256 => false;
  bool get hasDataPlane => false;
  int dpCapabilities() => 0;
  bool get hasHwAes => false;
  bool get hasHwSha256 => false;
  bool get hasDpV2 => false;
  bool get hasDpV3 => false;
  bool get hasBlake3 => false;
  bool get hasFastCdcDelta => false;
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
  }) => estThroughputMbps >= 220.0 ? 0 : (estThroughputMbps >= 25.0 ? 1 : 2);

  bool? tryIsCompressibleSample(Uint8List data) => null;
  (String hash16, Uint8List? lz4Bytes)? tryHashAndLz4Compress(
    Uint8List data, {
    required bool tryCompress,
  }) => null;
  (Uint8List bytes, String hash16)? tryLz4DecompressAndHash(
    Uint8List compressed,
    int expectedLen,
  ) => null;
  Uint8List? tryLz4Compress(Uint8List data) => null;
  Uint8List? tryLz4Decompress(Uint8List compressed, int expectedLen) => null;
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

  String? trySha256Hex(Uint8List data) => null;

  Uint8List? tryAes256GcmSeal({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List plaintext,
  }) => null;

  Uint8List? tryAes256GcmSealParts({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List prefix,
    required Uint8List body,
  }) => null;

  Uint8List? tryAes256GcmOpen({
    required Uint8List key,
    required Uint8List nonce,
    required int frameTypeCode,
    required Uint8List ciphertextWithTag,
  }) => null;

  (int handle, int port)? tryStartDpReceiver({
    required String destPath,
    required int fileSize,
    required int chunkSize,
    required int totalChunks,
    required Uint8List sessionKey,
    required bool encryptChunks,
    Uint8List? initialBitmask,
    int maxStreams = 16,
    int? socketBufBytes,
  }) => null;

  int tryStartDpSender({
    required String srcPath,
    required String host,
    required int port,
    required int fileSize,
    required int chunkSize,
    required int totalChunks,
    required Uint8List sessionKey,
    required bool encryptChunks,
    required int compressMode,
    Uint8List? initialBitmask,
    int streamCount = 4,
    int perStreamInflight = 4,
    int? socketBufBytes,
  }) => 0;

  DpStats? pollDpStats(int handleAddr) => null;
  void pauseDp(int handleAddr, bool paused) {}
  void cancelDp(int handleAddr) {}
  Uint8List? copyDpBitmask(int handleAddr, int totalChunks) => null;
  void freeDp(int handleAddr) {}

  int? tryXxh3_64(Uint8List data) => null;
  String? tryBlake3Hex(Uint8List data) => null;
  String? tryBlake3FileHex(String path) => null;
  int? tryFastCdcSignature({
    required String basePath,
    required String outSigPath,
    int avgChunkSize = 256 * 1024,
  }) => null;
  DeltaStats? tryFastCdcPlanDelta({
    required String srcPath,
    required String baseSigPath,
    required String outDeltaPath,
  }) => null;
  bool tryFastCdcApplyDelta({
    required String basePath,
    required String deltaPath,
    required String outDestPath,
  }) => false;
}
