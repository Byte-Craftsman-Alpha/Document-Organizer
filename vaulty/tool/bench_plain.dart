import 'dart:io';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

Future<void> _bench(Directory workDir, String label, int linkCount) async {
  final src = File('${workDir.path}/src_$label.bin');
  if (!await src.exists()) return;
  final sizeBytes = await src.length();
  final outDir = Directory('${workDir.path}/out_plain_${label}_$linkCount');
  if (await outDir.exists()) await outDir.delete(recursive: true);

  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final serverLinks = <TransferLink>[];
  final clientLinks = <TransferLink>[];
  final acceptSub = server.listen((sock) {
    serverLinks.add(
      TcpTransferLink(
        id: serverLinks.length + 1,
        medium: serverLinks.isEmpty ? TransferMedium.usb : TransferMedium.wifi,
        socket: sock,
      ),
    );
  });

  final setupSw = Stopwatch()..start();
  for (var i = 1; i <= linkCount; i++) {
    clientLinks.add(
      await TcpTransferLink.connect(
        id: i,
        medium: i == 1 ? TransferMedium.usb : TransferMedium.wifi,
        host: '127.0.0.1',
        port: server.port,
      ),
    );
  }
  while (serverLinks.length < linkCount) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  setupSw.stop();

  final chunkSize = adaptiveChunkSize(sizeBytes);
  final sw = Stopwatch()..start();
  final recvF = MultiPathEngine().receiveFile(outputDir: outDir, links: serverLinks);
  final sendSnap = await MultiPathEngine().sendFile(
    file: src,
    links: clientLinks,
    maxInFlightBytes: (chunkSize * linkCount * 2).clamp(8 * 1024 * 1024, 64 * 1024 * 1024),
  );
  final recvSnap = await recvF;
  sw.stop();

  final sec = sw.elapsedMilliseconds / 1000.0;
  final mb = sizeBytes / (1024 * 1024);
  final mbps = sec > 0 ? mb / sec : 0.0;
  final avgRtt = sendSnap.links.isEmpty
      ? 0.0
      : sendSnap.links.fold<double>(0, (s, l) => s + l.rttMs) / sendSnap.links.length;
  stdout.writeln(
    '${label.padRight(6)} | paths=${linkCount.toString().padRight(2)} | chunk=${(chunkSize ~/ 1024).toString().padLeft(4)} KB | '
    'time=${sec.toStringAsFixed(2).padLeft(5)}s | speed=${mbps.toStringAsFixed(1).padLeft(7)} MB/s | '
    'rtt=${avgRtt.toStringAsFixed(1).padLeft(4)}ms | hedge=${sendSnap.hedgedChunks} retry=${sendSnap.retriedChunks} | '
    'state=${recvSnap.state.name} (${setupSw.elapsedMilliseconds}ms setup)',
  );

  for (final l in [...clientLinks, ...serverLinks]) {
    await l.close();
  }
  await acceptSub.cancel();
  await server.close();
  await outDir.delete(recursive: true);
}

Future<void> main() async {
  final workDir = Directory('/tmp/vaulty-bench');
  stdout.writeln('=== Vaulty Multi-Path Engine Loopback Benchmark (PLAIN / No Pure-Dart AES) ===');
  for (final (label, paths) in [
    ('1MB', 1), ('1MB', 4),
    ('50MB', 1), ('50MB', 4), ('50MB', 8),
    ('250MB', 1), ('250MB', 4),
    ('1.1GB', 1), ('1.1GB', 4),
  ]) {
    await _bench(workDir, label, paths);
  }
  stdout.writeln('=== Done ===');
}
