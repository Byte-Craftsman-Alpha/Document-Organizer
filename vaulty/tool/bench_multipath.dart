import 'dart:io';
import 'dart:typed_data';
import 'package:vaulty/features/transfer/data/transfer_crypto.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

Future<void> _generateDummyFile(File file, int sizeBytes) async {
  final raf = await file.open(mode: FileMode.write);
  try {
    final block = Uint8List(1024 * 1024);
    for (var i = 0; i < block.length; i++) {
      block[i] = (i * 31 + 17) & 0xFF;
    }
    var remaining = sizeBytes;
    while (remaining > 0) {
      final len = remaining < block.length ? remaining : block.length;
      if (len == block.length) {
        await raf.writeFrom(block);
      } else {
        await raf.writeFrom(Uint8List.sublistView(block, 0, len));
      }
      remaining -= len;
    }
    await raf.flush();
  } finally {
    await raf.close();
  }
}

Future<void> _benchCase({
  required Directory workDir,
  required String label,
  required int sizeBytes,
  required int linkCount,
  required bool encrypted,
}) async {
  final src = File('${workDir.path}/src_$label.bin');
  if (!await src.exists() || (await src.length()) != sizeBytes) {
    stdout.write('Generating $label dummy file... ');
    await _generateDummyFile(src, sizeBytes);
    stdout.writeln('done');
  }
  final outDir = Directory('${workDir.path}/out_${label}_${linkCount}_${encrypted ? "enc" : "raw"}');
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

  final connectSw = Stopwatch()..start();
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
  connectSw.stop();

  TransferCrypto? senderCrypto;
  TransferCrypto? receiverCrypto;
  if (encrypted) {
    final sKp = await TransferCrypto.generateKeyPair();
    final rKp = await TransferCrypto.generateKeyPair();
    senderCrypto = await TransferCrypto.derive(
      localPair: sKp,
      remotePublicKeyBytes: await TransferCrypto.exportPublicKey(rKp),
    );
    receiverCrypto = await TransferCrypto.derive(
      localPair: rKp,
      remotePublicKeyBytes: await TransferCrypto.exportPublicKey(sKp),
    );
  }

  final chunkSize = adaptiveChunkSize(sizeBytes);
  final maxInFlight = chunkSize * linkCount * 2;
  final totalSw = Stopwatch()..start();

  final recvFuture = MultiPathEngine().receiveFile(
    outputDir: outDir,
    links: serverLinks,
    crypto: receiverCrypto,
  );
  final sendSnap = await MultiPathEngine().sendFile(
    file: src,
    links: clientLinks,
    crypto: senderCrypto,
    maxInFlightBytes: maxInFlight.clamp(8 * 1024 * 1024, 64 * 1024 * 1024),
  );
  final recvSnap = await recvFuture;
  totalSw.stop();

  final seconds = totalSw.elapsedMilliseconds / 1000.0;
  final mb = sizeBytes / (1024 * 1024);
  final mbps = seconds > 0 ? mb / seconds : 0.0;
  final avgRtt = sendSnap.links.isEmpty
      ? 0.0
      : sendSnap.links.fold<double>(0, (s, l) => s + l.rttMs) /
          sendSnap.links.length;

  stdout.writeln(
    '${label.padRight(7)} | paths=${linkCount.toString().padRight(2)} | '
    'chunk=${(chunkSize ~/ 1024).toString().padLeft(4)} KB | '
    '${(encrypted ? "AES-GCM" : "PLAIN  ")} | '
    'time=${seconds.toStringAsFixed(2).padLeft(6)}s | '
    'speed=${mbps.toStringAsFixed(1).padLeft(7)} MB/s | '
    'rtt=${avgRtt.toStringAsFixed(1).padLeft(4)}ms | '
    'hedge=${sendSnap.hedgedChunks} retry=${sendSnap.retriedChunks} | '
    'state=${recvSnap.state.name} (${connectSw.elapsedMilliseconds}ms setup)',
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
  await workDir.create(recursive: true);
  stdout.writeln('=== Vaulty Multi-Path Engine Loopback Benchmark (Linux) ===');
  try {
    await _benchCase(workDir: workDir, label: '1MB', sizeBytes: 1 * 1024 * 1024, linkCount: 1, encrypted: true);
    await _benchCase(workDir: workDir, label: '1MB', sizeBytes: 1 * 1024 * 1024, linkCount: 4, encrypted: true);
    await _benchCase(workDir: workDir, label: '50MB', sizeBytes: 50 * 1024 * 1024, linkCount: 1, encrypted: true);
    await _benchCase(workDir: workDir, label: '50MB', sizeBytes: 50 * 1024 * 1024, linkCount: 4, encrypted: true);
    await _benchCase(workDir: workDir, label: '50MB', sizeBytes: 50 * 1024 * 1024, linkCount: 8, encrypted: true);
    await _benchCase(workDir: workDir, label: '250MB', sizeBytes: 250 * 1024 * 1024, linkCount: 1, encrypted: true);
    await _benchCase(workDir: workDir, label: '250MB', sizeBytes: 250 * 1024 * 1024, linkCount: 4, encrypted: true);
    await _benchCase(workDir: workDir, label: '1.1GB', sizeBytes: 1126 * 1024 * 1024, linkCount: 4, encrypted: true);
  } finally {
    // Keep dummy files for the adb USB benchmark? Let's report first; shell script cleans up.
    stdout.writeln('=== Loopback Benchmark Complete ===');
  }
}
