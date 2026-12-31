import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import '../domain/transfer_framing.dart';
import '../domain/transfer_models.dart';

/// Abstract transport pipe used by [MultiPathEngine] and [DynamicScheduler].
abstract class TransferLink {
  int get id;
  TransferMedium get medium;
  bool get isConnected;
  String? get remoteHost => null;
  Stream<TransferFrame> get frames;
  Future<void> sendFrame(TransferFrame frame);

  /// Zero-copy scatter frame write: sends `frameHeader || prefix || payload`
  /// without allocating or copying a combined multi-megabyte payload buffer.
  Future<void> sendFrameParts({
    required FrameType type,
    required Uint8List nonce,
    Uint8List? prefix,
    required Uint8List payload,
  }) {
    if (prefix == null || prefix.isEmpty) {
      return sendFrame(TransferFrame(type: type, nonce: nonce, payload: payload));
    }
    final merged = Uint8List(prefix.length + payload.length);
    merged.setRange(0, prefix.length, prefix);
    merged.setRange(prefix.length, merged.length, payload);
    return sendFrame(TransferFrame(type: type, nonce: nonce, payload: merged));
  }

  Future<void> close();
}

/// High-throughput TCP link with `TCP_NODELAY` enabled and stream-safe framing.
class TcpTransferLink implements TransferLink {
  TcpTransferLink({
    required this.id,
    required this.medium,
    required Socket socket,
    void Function(Object error)? onDisconnect,
  }) : _socket = socket {
    try {
      _socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    _sub = _socket.listen(
      (bytes) {
        try {
          _decoder.add(bytes);
          for (final frame in _decoder.takeFrames()) {
            if (!_controller.isClosed) _controller.add(frame);
          }
        } catch (e) {
          _connected = false;
          onDisconnect?.call(e);
          close();
        }
      },
      onError: (Object e) {
        _connected = false;
        onDisconnect?.call(e);
        close();
      },
      onDone: () {
        _connected = false;
        onDisconnect?.call('EOF');
        close();
      },
      cancelOnError: true,
    );
  }

  static Future<TcpTransferLink> connect({
    required int id,
    required TransferMedium medium,
    required String host,
    required int port,
    Duration timeout = const Duration(seconds: 4),
    void Function(Object error)? onDisconnect,
  }) async {
    final socket = await Socket.connect(host, port, timeout: timeout);
    return TcpTransferLink(
      id: id,
      medium: medium,
      socket: socket,
      onDisconnect: onDisconnect,
    );
  }

  @override
  final int id;
  @override
  final TransferMedium medium;

  final Socket _socket;
  final _decoder = FrameDecoder();
  final _controller = StreamController<TransferFrame>();
  StreamSubscription<Uint8List>? _sub;
  Future<void> _writeTail = Future.value();
  bool _connected = true;

  @override
  bool get isConnected => _connected;

  @override
  String? get remoteHost {
    try {
      return _socket.remoteAddress.address;
    } catch (_) {
      return null;
    }
  }

  @override
  Stream<TransferFrame> get frames => _controller.stream;

  @override
  Future<void> sendFrame(TransferFrame frame) => sendFrameParts(
    type: frame.type,
    nonce: frame.nonce,
    payload: frame.payload,
  );

  @override
  Future<void> sendFrameParts({
    required FrameType type,
    required Uint8List nonce,
    Uint8List? prefix,
    required Uint8List payload,
  }) {
    if (!_connected) return Future.error(const SocketException('Link closed'));
    final prefixLen = prefix?.length ?? 0;
    final payloadLen = prefixLen + payload.length;
    final header = TransferFrame.encodeHeader(
      type: type,
      nonce: nonce,
      payloadLength: payloadLen,
    );
    final totalLen = header.length + payloadLen;
    final job = _writeTail.then((_) async {
      if (!_connected) return;
      _socket.add(header);
      if (prefix != null && prefix.isNotEmpty) _socket.add(prefix);
      if (payload.isNotEmpty) _socket.add(payload);
      // Do NOT await _socket.flush() per chunk on large transfers — flushing stalls
      // the OS TCP send window and cuts multi-stream throughput dramatically.
      if (totalLen < 4096) {
        await _socket.flush();
      }
    });
    _writeTail = job.then((_) {}, onError: (Object _) {});
    return job;
  }

  @override
  Future<void> close() async {
    if (!_connected && _controller.isClosed) return;
    _connected = false;
    await _sub?.cancel();
    try {
      await _socket.close();
    } catch (_) {}
    if (!_controller.isClosed) {
      if (_controller.hasListener) {
        await _controller.close();
      } else {
        // Avoid hanging forever on single-subscription controllers with buffered events.
        _controller.close();
      }
    }
  }
}
