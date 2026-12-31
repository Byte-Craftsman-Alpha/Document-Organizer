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
  Stream<TransferFrame> get frames;
  Future<void> sendFrame(TransferFrame frame);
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
  Stream<TransferFrame> get frames => _controller.stream;

  @override
  Future<void> sendFrame(TransferFrame frame) {
    if (!_connected) return Future.error(const SocketException('Link closed'));
    final encoded = frame.encode();
    final job = _writeTail.then((_) async {
      if (!_connected) return;
      _socket.add(encoded);
      // Do NOT await _socket.flush() per chunk on large transfers — flushing stalls
      // the OS TCP send window and cuts multi-stream throughput dramatically.
      if (encoded.length < 4096) {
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
