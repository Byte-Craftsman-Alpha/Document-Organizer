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
  static const maxPayloadSize = 12 * 1024 * 1024; // 12 MB ceiling for 8 MB chunks + header/tag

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
}

/// Stream-safe incremental parser handling partial reads and coalesced TCP frames.
class FrameDecoder {
  final _buffer = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);

  void add(Uint8List chunk) {
    if (_pending.isEmpty) {
      _pending = chunk;
    } else {
      _buffer
        ..add(_pending)
        ..add(chunk);
      _pending = _buffer.takeBytes();
    }
  }

  /// Extracts all complete frames currently buffered.
  /// Throws [FormatException] if magic bytes or payload length are invalid.
  List<TransferFrame> takeFrames() {
    final frames = <TransferFrame>[];
    var offset = 0;
    while (_pending.length - offset >= TransferFrame.headerSize) {
      if (_pending[offset] != TransferFrame.magic0 ||
          _pending[offset + 1] != TransferFrame.magic1) {
        throw const FormatException('Invalid frame magic bytes');
      }
      final ver = _pending[offset + 2];
      if (ver != TransferFrame.version) {
        throw FormatException('Unsupported frame version: $ver');
      }
      final type = FrameType.fromCode(_pending[offset + 3]);
      if (type == null) {
        throw FormatException(
          'Unknown frame type: ${_pending[offset + 3]}',
        );
      }
      final header = ByteData.sublistView(
        _pending,
        offset,
        offset + TransferFrame.headerSize,
      );
      final length = header.getUint32(4, Endian.big);
      if (length > TransferFrame.maxPayloadSize) {
        throw FormatException('Frame payload exceeds limit: $length');
      }
      final frameTotal = TransferFrame.headerSize + length;
      if (_pending.length - offset < frameTotal) {
        break; // wait for more bytes
      }
      final nonce = Uint8List.fromList(
        _pending.sublist(offset + 8, offset + 20),
      );
      final payload = Uint8List.fromList(
        _pending.sublist(offset + 20, offset + frameTotal),
      );
      frames.add(TransferFrame(type: type, nonce: nonce, payload: payload));
      offset += frameTotal;
    }
    if (offset > 0) {
      _pending = offset >= _pending.length
          ? Uint8List(0)
          : Uint8List.sublistView(_pending, offset);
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
