import 'dart:io';
import 'package:vaulty/features/transfer/data/lan_discovery.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

/// CLI sender using the exact same MultiPathEngine as the Flutter GUI.
/// Usage: dart run tool/vaulty_send.dart `host` `file_path` `[streams=4]` `[port=45789]`
Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('Usage: dart run tool/vaulty_send.dart <host> <file_path> [streams] [port]');
    exit(64);
  }
  final positional = args.where((a) => !a.startsWith('--')).toList();
  final host = positional[0];
  final file = File(positional[1]);
  final streams = positional.length >= 3 ? int.parse(positional[2]) : 4;
  final port = positional.length >= 4 ? int.parse(positional[3]) : LanDiscovery.defaultTransferPort;
  if (!await file.exists()) {
    stderr.writeln('File not found: ${file.path}');
    exit(66);
  }
  final size = await file.length();
  stdout.writeln('Sending ${file.path} ($size bytes) to $host:$port over $streams stream(s)...');

  // Connect all parallel streams concurrently for faster session setup.
  final links = await Future.wait(
    List.generate(
      streams,
      (idx) => TcpTransferLink.connect(
        id: idx + 1,
        medium: host == '127.0.0.1' ? TransferMedium.usb : TransferMedium.wifi,
        host: host,
        port: port,
      ),
    ),
  );

  final sw = Stopwatch()..start();
  final engine = MultiPathEngine(
    onSnapshot: (s) {
      final pct = (s.progress * 100).toStringAsFixed(0);
      final mbps = (s.aggregateSpeedBps / (1024 * 1024)).toStringAsFixed(2);
      final pin = s.pairingPin != null ? ' PIN=${s.pairingPin}' : '';
      stdout.writeln(
        '[${s.state.name}] $pct% (${s.completedChunks}/${s.totalChunks}) $mbps MB/s$pin${s.error != null ? ' ERR=${s.error}' : ''}',
      );
    },
  );
  final turbo = args.contains('--turbo');
  final compress = args.contains('--compress');
  final plain = args.contains('--plain');
  final result = await engine.sendFile(
    file: file,
    links: links,
    enableEncryption: !plain,
    encryptChunks: !(plain || turbo),
    autoCompress: compress,
    waitForApproval: true,
    senderName: '${Platform.localHostname} (Linux Desktop)',
    estimatedMaxMbps: turbo ? 30.0 : 5.0,
  );
  sw.stop();
  for (final l in links) {
    await l.close();
  }
  final totalSec = sw.elapsedMilliseconds / 1000.0;
  final realMbps = (size / (1024 * 1024)) / (totalSec > 0 ? totalSec : 1);
  stdout.writeln(
    'FINAL: state=${result.state.name} elapsed=${totalSec.toStringAsFixed(2)}s avg=${realMbps.toStringAsFixed(2)} MB/s chunks=${result.completedChunks}/${result.totalChunks}',
  );
  exit(result.state == TransferState.completed ? 0 : 1);
}
