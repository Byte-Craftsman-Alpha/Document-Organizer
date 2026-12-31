import 'dart:typed_data';
import '../domain/transfer_models.dart';

/// Binary wire frame envelope:
/// [magic: 2B 'VT'][version: 1B = 1][type: 1B][length: 4B BE][nonce: 12B][payload: NB]
class TransferFrame {
  const TransferFrame({
    required this.type,
    required this.nonce,
    required this.payload,
  });

  static const magic0 = 0x56; // 'V'
  static const magic1 = 0x54; // 'T'
  static const version = 0x01;
  static const headerSize = 20; // 2 + 1 + 1 + 4 + 12
  static const maxPayloadSize = 16 * 1024 * 1024 + 64 * 1024; // Aligned with DS1 Rust core

  final FrameType type;
  final Uint8List nonce; // 12 bytes
  final Uint8List payload;

  Uint8List encode() {
    if (nonce.length != 12) {
      throw ArgumentError.value(nonce.length, 'nonce', 'Must be 12 bytes');
    }
    final out = Uint8List(headerSize + payload.length);
    final header = ByteData.sublistView(out, 0, headerSize);
    out[0] = magic0;
    out[1] = magic1;
    out[2] = version;
    out[3] = type.code;
    header.setUint32(4, payload.length, Endian.big);
    out.setRange(8, 20, nonce);
    out.setRange(20, out.length, payload);
    return out;
  }

  /// Encodes only the 20-byte frame header for zero-copy scatter socket writes.
  static Uint8List encodeHeader({
    required FrameType type,
    required Uint8List nonce,
    required int payloadLength,
  }) {
    if (nonce.length != 12) {
      throw ArgumentError.value(nonce.length, 'nonce', 'Must be 12 bytes');
    }
    final out = Uint8List(headerSize);
    final header = ByteData.sublistView(out);
    out[0] = magic0;
    out[1] = magic1;
    out[2] = version;
    out[3] = type.code;
    header.setUint32(4, payloadLength, Endian.big);
    out.setRange(8, 20, nonce);
    return out;
  }
}

/// Stream-safe **O(N) amortized** incremental frame parser.
///
/// Uses a single compacting, geometrically growing buffer instead of copying
/// the entire pending chunk on every TCP packet (eliminates the O(N²) bandwidth
/// amplification on 4–8 MB chunks over 16–64 KB TCP reads!).
class FrameDecoder {
  Uint8List _buf = Uint8List(64 * 1024);
  int _read = 0;
  int _write = 0;

  int get bufferedBytes => _write - _read;

  void add(Uint8List chunk) {
    final n = chunk.length;
    if (n == 0) return;

    final freeTail = _buf.length - _write;
    if (freeTail < n) {
      final avail = _write - _read;
      // Compact in-place first when read cursor has advanced significantly.
      if (avail + n <= _buf.length) {
        if (_read > 0) {
          _buf.setRange(0, avail, _buf, _read);
          _read = 0;
          _write = avail;
        }
      } else {
        // Geometric 2× growth to keep appends amortized O(1).
        var nextCap = _buf.length;
        final needed = avail + n;
        while (nextCap < needed) {
          nextCap *= 2;
        }
        final next = Uint8List(nextCap);
        if (avail > 0) {
          next.setRange(0, avail, _buf, _read);
        }
        _buf = next;
        _read = 0;
        _write = avail;
      }
    }

    _buf.setRange(_write, _write + n, chunk);
    _write += n;
  }

  /// Extracts all complete frames currently buffered.
  /// Throws [FormatException] if magic bytes or payload length are invalid.
  List<TransferFrame> takeFrames() {
    final frames = <TransferFrame>[];
    while (_write - _read >= TransferFrame.headerSize) {
      if (_buf[_read] != TransferFrame.magic0 ||
          _buf[_read + 1] != TransferFrame.magic1) {
        throw const FormatException('Invalid frame magic bytes');
      }
      final ver = _buf[_read + 2];
      if (ver != TransferFrame.version) {
        throw FormatException('Unsupported frame version: $ver');
      }
      final type = FrameType.fromCode(_buf[_read + 3]);
      if (type == null) {
        throw FormatException('Unknown frame type: ${_buf[_read + 3]}');
      }
      final header = ByteData.sublistView(
        _buf,
        _read,
        _read + TransferFrame.headerSize,
      );
      final length = header.getUint32(4, Endian.big);
      if (length > TransferFrame.maxPayloadSize) {
        throw FormatException('Frame payload exceeds limit: $length');
      }
      final frameTotal = TransferFrame.headerSize + length;
      if (_write - _read < frameTotal) {
        break; // wait for more bytes
      }
      final nonce = Uint8List.fromList(
        Uint8List.sublistView(_buf, _read + 8, _read + 20),
      );
      final payload = Uint8List.fromList(
        Uint8List.sublistView(_buf, _read + 20, _read + frameTotal),
      );
      frames.add(TransferFrame(type: type, nonce: nonce, payload: payload));
      _read += frameTotal;
    }

    // Reset cursors eagerly when drained so subsequent frames hit index 0.
    if (_read == _write) {
      _read = 0;
      _write = 0;
      // Release oversized scratch buffer once drained after a huge burst (> 16 MB).
      if (_buf.length > 16 * 1024 * 1024) {
        _buf = Uint8List(256 * 1024);
      }
    }
    return frames;
  }
}

/// Chunk payload codec: [chunkIndex: 4B BE][offset: 8B BE][rawBytes]
abstract final class ChunkCodec {
  static const headerBytes = 12;

  static Uint8List encodeChunk(int chunkIndex, int offset, Uint8List data) {
    final out = Uint8List(headerBytes + data.length);
    final bd = ByteData.sublistView(out, 0, headerBytes);
    bd.setUint32(0, chunkIndex, Endian.big);
    bd.setUint64(4, offset, Endian.big);
    out.setRange(headerBytes, out.length, data);
    return out;
  }

  static (int index, int offset, Uint8List data) decodeChunk(
    Uint8List payload,
  ) {
    if (payload.length < headerBytes) {
      throw const FormatException('Truncated chunk header');
    }
    final bd = ByteData.sublistView(payload, 0, headerBytes);
    final index = bd.getUint32(0, Endian.big);
    final offset = bd.getUint64(4, Endian.big);
    final data = Uint8List.sublistView(payload, headerBytes);
    return (index, offset, data);
  }

  /// Streaming chunk codec with inline 16-byte ASCII fast hash (avoids pre-reading file twice):
  /// [chunkIndex: 4B BE][offset: 8B BE][hashAscii: 16B][rawBytes]
  static const streamHeaderBytes = 28;

  /// Encodes only the 12-byte chunk header for zero-copy scatter framing/encryption.
  static Uint8List encodeChunkHeader(int chunkIndex, int offset) {
    final out = Uint8List(headerBytes);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, chunkIndex, Endian.big);
    bd.setUint64(4, offset, Endian.big);
    return out;
  }

  /// Encodes only the 28-byte streaming chunk header for zero-copy scatter framing/encryption.
  static Uint8List encodeStreamChunkHeader(
    int chunkIndex,
    int offset,
    String hash16,
  ) {
    final out = Uint8List(streamHeaderBytes);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, chunkIndex, Endian.big);
    bd.setUint64(4, offset, Endian.big);
    final hashBytes = hash16.codeUnits;
    for (var i = 0; i < 16; i++) {
      out[12 + i] = i < hashBytes.length ? hashBytes[i] : 0x30;
    }
    return out;
  }

  static Uint8List encodeChunkWithHash(
    int chunkIndex,
    int offset,
    String hash16,
    Uint8List data,
  ) {
    final out = Uint8List(streamHeaderBytes + data.length);
    final bd = ByteData.sublistView(out, 0, streamHeaderBytes);
    bd.setUint32(0, chunkIndex, Endian.big);
    bd.setUint64(4, offset, Endian.big);
    final hashBytes = hash16.codeUnits;
    for (var i = 0; i < 16; i++) {
      out[12 + i] = i < hashBytes.length ? hashBytes[i] : 0x30;
    }
    out.setRange(streamHeaderBytes, out.length, data);
    return out;
  }

  static (int index, int offset, String hash16, Uint8List data)
  decodeChunkWithHash(Uint8List payload) {
    if (payload.length < streamHeaderBytes) {
      throw const FormatException('Truncated streaming chunk header');
    }
    final bd = ByteData.sublistView(payload, 0, streamHeaderBytes);
    final index = bd.getUint32(0, Endian.big);
    final offset = bd.getUint64(4, Endian.big);
    final hash16 = String.fromCharCodes(
      Uint8List.sublistView(payload, 12, 28),
    );
    final data = Uint8List.sublistView(payload, streamHeaderBytes);
    return (index, offset, hash16, data);
  }

  /// ACK/NACK payload: [chunkIndex: 4B BE][status: 1B]
  static Uint8List encodeAck(int chunkIndex, {int status = 0}) {
    final out = Uint8List(5);
    ByteData.sublistView(out, 0, 5).setUint32(0, chunkIndex, Endian.big);
    out[4] = status;
    return out;
  }

  static (int index, int status) decodeAck(Uint8List payload) {
    if (payload.length < 5) {
      throw const FormatException('Truncated ack payload');
    }
    final index = ByteData.sublistView(payload, 0, 5).getUint32(0, Endian.big);
    return (index, payload[4]);
  }
}
