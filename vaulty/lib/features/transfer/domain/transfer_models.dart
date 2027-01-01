import 'dart:convert';
import 'dart:typed_data';

/// Supported physical/logical communication mediums for multi-path transfer.
enum TransferMedium {
  wifi('Wi-Fi LAN'),
  usb('USB'),
  internet('Internet'),
  bluetooth('Bluetooth');

  const TransferMedium(this.label);
  final String label;
}

enum LinkState { connecting, active, degraded, closed }

enum TransferState {
  idle,
  scanning,
  preparing,
  waitingApproval,
  transferring,
  reconstructing,
  paused,
  verifying,
  completed,
  declined,
  failed,
  cancelled,
}

/// Frame types carried inside the binary "VT" protocol envelope.
enum FrameType {
  hello(0x01),
  pairOk(0x02),
  manifest(0x03),
  chunk(0x04),
  ack(0x05),
  nack(0x06),
  bitmask(0x07),
  ping(0x08),
  pong(0x09),
  cancel(0x0A),
  done(0x0B),
  approve(0x0C),
  decline(0x0D),
  pause(0x0E),
  resume(0x0F),
  completeAck(0x10),
  compressedChunk(0x11),
  dpReady(0x12),
  deltaPlan(0x13);

  const FrameType(this.code);
  final int code;

  static FrameType? fromCode(int code) {
    for (final t in FrameType.values) {
      if (t.code == code) return t;
    }
    return null;
  }
}

/// Adaptive chunk size based on file length to maximize throughput on large files.
int adaptiveChunkSize(int fileBytes) {
  if (fileBytes <= 4 * 1024 * 1024) return 256 * 1024; // 256 KB
  if (fileBytes <= 64 * 1024 * 1024) return 1024 * 1024; // 1 MB
  if (fileBytes <= 256 * 1024 * 1024) return 4 * 1024 * 1024; // 4 MB
  return 8 * 1024 * 1024; // 8 MB
}

/// Compact bitset tracking received/acknowledged chunks for resume & dedup.
class ChunkBitmask {
  ChunkBitmask(this.totalChunks) : _bytes = Uint8List((totalChunks + 7) >> 3);

  ChunkBitmask._raw(this.totalChunks, this._bytes);

  final int totalChunks;
  final Uint8List _bytes;

  bool get(int index) {
    if (index < 0 || index >= totalChunks) return false;
    return (_bytes[index >> 3] & (1 << (index & 7))) != 0;
  }

  /// Sets bit at [index]. Returns true if it transitioned from 0 -> 1.
  bool set(int index) {
    if (index < 0 || index >= totalChunks) return false;
    final byteIndex = index >> 3;
    final mask = 1 << (index & 7);
    final wasSet = (_bytes[byteIndex] & mask) != 0;
    _bytes[byteIndex] |= mask;
    return !wasSet;
  }

  int get completedCount {
    var count = 0;
    for (var i = 0; i < totalChunks; i++) {
      if (get(i)) count++;
    }
    return count;
  }

  bool get isComplete => completedCount == totalChunks;

  double get fraction =>
      totalChunks == 0 ? 1.0 : completedCount / totalChunks;

  List<int> missingIndices() => [
    for (var i = 0; i < totalChunks; i++)
      if (!get(i)) i,
  ];

  Uint8List toBytes() => Uint8List.fromList(_bytes);

  String toBase64() => base64Encode(_bytes);

  static ChunkBitmask fromBytes(int totalChunks, Uint8List raw) {
    final expected = (totalChunks + 7) >> 3;
    final copy = Uint8List(expected);
    for (var i = 0; i < expected && i < raw.length; i++) {
      copy[i] = raw[i];
    }
    return ChunkBitmask._raw(totalChunks, copy);
  }

  static ChunkBitmask fromBase64(int totalChunks, String b64) =>
      fromBytes(totalChunks, base64Decode(b64));
}

/// Complete manifest exchanged before chunk transfer begins.
class TransferManifest {
  const TransferManifest({
    required this.transferId,
    required this.fileName,
    required this.sizeBytes,
    required this.chunkSize,
    required this.totalChunks,
    required this.wholeFileSha256,
    required this.chunkHashes,
    required this.createdAtMs,
    this.sourceModifiedMs,
    this.senderName,
    this.estimatedMaxMbps,
    this.mediums = const [],
  });

  final String transferId;
  final String fileName;
  final int sizeBytes;
  final int chunkSize;
  final int totalChunks;
  final String wholeFileSha256;
  final List<String> chunkHashes;
  final int createdAtMs;
  final int? sourceModifiedMs;
  final String? senderName;
  final double? estimatedMaxMbps;
  final List<String> mediums;

  int lengthOfChunk(int index) {
    final start = index * chunkSize;
    final remaining = sizeBytes - start;
    if (remaining <= 0) return 0;
    return remaining < chunkSize ? remaining : chunkSize;
  }

  Map<String, dynamic> toJson() => {
    'transferId': transferId,
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    'chunkSize': chunkSize,
    'totalChunks': totalChunks,
    'wholeFileSha256': wholeFileSha256,
    'chunkHashes': chunkHashes,
    'createdAtMs': createdAtMs,
    'sourceModifiedMs': sourceModifiedMs,
    'senderName': senderName,
    'estimatedMaxMbps': estimatedMaxMbps,
    'mediums': mediums,
  };

  factory TransferManifest.fromJson(Map<String, dynamic> json) =>
      TransferManifest(
        transferId: json['transferId'] as String,
        fileName: json['fileName'] as String,
        sizeBytes: json['sizeBytes'] as int,
        chunkSize: json['chunkSize'] as int,
        totalChunks: json['totalChunks'] as int,
        wholeFileSha256: json['wholeFileSha256'] as String,
        chunkHashes: (json['chunkHashes'] as List<dynamic>).cast<String>(),
        createdAtMs: json['createdAtMs'] as int,
        sourceModifiedMs: json['sourceModifiedMs'] as int?,
        senderName: json['senderName'] as String?,
        estimatedMaxMbps: (json['estimatedMaxMbps'] as num?)?.toDouble(),
        mediums: ((json['mediums'] as List<dynamic>?) ?? const [])
            .cast<String>(),
      );
}

/// Real-time EWMA metrics for a single physical link.
class LinkMetrics {
  const LinkMetrics({
    required this.linkId,
    required this.medium,
    this.speedBps = 1024 * 1024,
    this.rttMs = 20,
    this.inFlightBytes = 0,
    this.bytesTransferred = 0,
    this.errorCount = 0,
    this.penalty = 1.0,
    this.state = LinkState.active,
  });

  final int linkId;
  final TransferMedium medium;
  final double speedBps;
  final double rttMs;
  final int inFlightBytes;
  final int bytesTransferred;
  final int errorCount;
  final double penalty;
  final LinkState state;

  /// Estimated seconds to finish [extraBytes] queued behind current in-flight data.
  double estimateEtaSeconds(int extraBytes) {
    final safeSpeed = speedBps < 1024 ? 1024.0 : speedBps;
    return ((inFlightBytes + extraBytes) / safeSpeed + (rttMs / 1000.0)) *
        penalty;
  }

  LinkMetrics copyWith({
    double? speedBps,
    double? rttMs,
    int? inFlightBytes,
    int? bytesTransferred,
    int? errorCount,
    double? penalty,
    LinkState? state,
  }) => LinkMetrics(
    linkId: linkId,
    medium: medium,
    speedBps: speedBps ?? this.speedBps,
    rttMs: rttMs ?? this.rttMs,
    inFlightBytes: inFlightBytes ?? this.inFlightBytes,
    bytesTransferred: bytesTransferred ?? this.bytesTransferred,
    errorCount: errorCount ?? this.errorCount,
    penalty: penalty ?? this.penalty,
    state: state ?? this.state,
  );
}

/// UI-ready immutable snapshot of an active or completed transfer session.
class TransferSnapshot {
  const TransferSnapshot({
    this.state = TransferState.idle,
    this.fileName,
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.completedChunks = 0,
    this.totalChunks = 0,
    this.aggregateSpeedBps = 0,
    this.hedgedChunks = 0,
    this.retriedChunks = 0,
    this.links = const [],
    this.pairingPin,
    this.error,
    this.outputPath,
    this.stageIndex = 0,
    this.stageTitle,
    this.stageDetail,
    this.cancelledBy,
  });

  final TransferState state;
  final String? fileName;
  final int totalBytes;
  final int transferredBytes;
  final int completedChunks;
  final int totalChunks;
  final double aggregateSpeedBps;
  final int hedgedChunks;
  final int retriedChunks;
  final List<LinkMetrics> links;
  final String? pairingPin;
  final String? error;
  final String? outputPath;
  /// 0=Connect, 1=Prepare/Chunk/Delta, 2=Approve, 3=Transfer, 4=Finalize/Verify, 5=Done.
  final int stageIndex;
  final String? stageTitle;
  final String? stageDetail;
  final String? cancelledBy;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);

  Duration? get eta {
    if (aggregateSpeedBps <= 1 || transferredBytes >= totalBytes) return null;
    final seconds = ((totalBytes - transferredBytes) / aggregateSpeedBps)
        .clamp(0, 86400)
        .round();
    return Duration(seconds: seconds);
  }

  TransferSnapshot copyWith({
    TransferState? state,
    String? fileName,
    int? totalBytes,
    int? transferredBytes,
    int? completedChunks,
    int? totalChunks,
    double? aggregateSpeedBps,
    int? hedgedChunks,
    int? retriedChunks,
    List<LinkMetrics>? links,
    String? pairingPin,
    String? error,
    String? outputPath,
    int? stageIndex,
    String? stageTitle,
    String? stageDetail,
    String? cancelledBy,
    bool clearError = false,
  }) => TransferSnapshot(
    state: state ?? this.state,
    fileName: fileName ?? this.fileName,
    totalBytes: totalBytes ?? this.totalBytes,
    transferredBytes: transferredBytes ?? this.transferredBytes,
    completedChunks: completedChunks ?? this.completedChunks,
    totalChunks: totalChunks ?? this.totalChunks,
    aggregateSpeedBps: aggregateSpeedBps ?? this.aggregateSpeedBps,
    hedgedChunks: hedgedChunks ?? this.hedgedChunks,
    retriedChunks: retriedChunks ?? this.retriedChunks,
    links: links ?? this.links,
    pairingPin: pairingPin ?? this.pairingPin,
    error: clearError ? null : (error ?? this.error),
    outputPath: outputPath ?? this.outputPath,
    stageIndex: stageIndex ?? this.stageIndex,
    stageTitle: stageTitle ?? this.stageTitle,
    stageDetail: stageDetail ?? this.stageDetail,
    cancelledBy: cancelledBy ?? this.cancelledBy,
  );
}

/// Discovered peer endpoint on local network or tunnel.
class TransferPeer {
  const TransferPeer({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    required this.mediums,
    required this.lastSeen,
    this.isReceiving = false,
    this.maxEstimatedMbps,
    this.hasUsb3 = false,
    this.cpuCores,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final Set<TransferMedium> mediums;
  final DateTime lastSeen;
  final bool isReceiving;
  final double? maxEstimatedMbps;
  final bool hasUsb3;
  final int? cpuCores;

  String toQrPayload() => jsonEncode({
    'v': 1,
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    'receiving': isReceiving,
    'maxMbps': maxEstimatedMbps,
    'usb3': hasUsb3,
    'cores': cpuCores,
    'mediums': mediums.map((m) => m.name).toList(),
  });

  static TransferPeer? fromQrPayload(String raw) {
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (map['v'] != 1) return null;
      return TransferPeer(
        id: map['id'] as String,
        name: map['name'] as String,
        host: map['host'] as String,
        port: map['port'] as int,
        isReceiving: map['receiving'] == true,
        maxEstimatedMbps: (map['maxMbps'] as num?)?.toDouble(),
        hasUsb3: map['usb3'] == true,
        cpuCores: map['cores'] as int?,
        mediums: (map['mediums'] as List<dynamic>)
            .map(
              (n) => TransferMedium.values.firstWhere(
                (m) => m.name == n,
                orElse: () => TransferMedium.wifi,
              ),
            )
            .toSet(),
        lastSeen: DateTime.now(),
      );
    } catch (_) {
      return null;
    }
  }
}
