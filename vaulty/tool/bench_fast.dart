import 'dart:io';
import 'dart:typed_data';
import 'package:vaulty/features/transfer/domain/capability_detector.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

Future<void> _gen(File f, int size) async {
  final raf = await f.open(mode: FileMode.write);
  try {
    final buf = Uint8List(1024 * 1024);
    for (var i = 0; i < buf.length; i++) {
      buf[i] = (i * 37 + 13) & 0xFF;
    }
    var rem = size;
    while (rem > 0) {
      final len = rem < buf.length ? rem : buf.length;
      await raf.writeFrom(len == buf.length ? buf : Uint8List.sublistView(buf, 0, len));
      rem -= len;
    }
    await raf.flush();
  } finally {
    await raf.close();
  }
}

Future<void> _runCase(Directory dir, String label, int size, int paths) async {
  final src = File('${dir.path}/f_$label.bin');
  if (!await src.exists() || await src.length() != size) {
    await _gen(src, size);
  }
  final outDir = Directory('${dir.path}/out_${label}_$paths');
  if (await outDir.exists()) await outDir.delete(recursive: true);

  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final sLinks = <TransferLink>[];
  final cLinks = <TransferLink>[];
  final sub = server.listen((s) {
    sLinks.add(TcpTransferLink(id: sLinks.length + 1, medium: TransferMedium.usb, socket: s));
  });
  for (var i = 1; i <= paths; i++) {
    cLinks.add(await TcpTransferLink.connect(id: i, medium: i == 1 ? TransferMedium.usb : TransferMedium.wifi, host: '127.0.0.1', port: server.port));
  }
  while (sLinks.length < paths) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }

  final chunkSize = adaptiveChunkSize(size);
  final sw = Stopwatch()..start();
  final recvF = MultiPathEngine().receiveFile(outputDir: outDir, links: sLinks);
  final sendS = await MultiPathEngine().sendFile(
    file: src,
    links: cLinks,
    fastHash: true,
    maxInFlightBytes: (chunkSize * paths * 2).clamp(8 * 1024 * 1024, 64 * 1024 * 1024),
  );
  final recvS = await recvF;
  sw.stop();

  final sec = (sw.elapsedMicroseconds / 1e6).clamp(0.001, 9999.0);
  final mb = size / (1024 * 1024);
  final mbps = mb / sec;
  final avgRtt = sendS.links.isEmpty
      ? 0.0
      : sendS.links.fold<double>(0, (s, l) => s + l.rttMs) / sendS.links.length;
  stdout.writeln(
    '${label.padRight(8)} | ${size.toString().padLeft(10)} B | '
    'paths=$paths | chunk=${(chunkSize ~/ 1024).toString().padLeft(4)} KB | '
    'time=${sec.toStringAsFixed(3).padLeft(6)}s | speed=${mbps.toStringAsFixed(1).padLeft(7)} MB/s | '
    'rtt=${avgRtt.toStringAsFixed(1).padLeft(4)}ms | hedge=${sendS.hedgedChunks} retry=${sendS.retriedChunks} | ${recvS.state.name}',
  );

  for (final l in [...cLinks, ...sLinks]) {
    await l.close();
  }
  await sub.cancel();
  await server.close();
  await outDir.delete(recursive: true);
}

Future<void> main() async {
  final caps = await CapabilityDetector.detect();
  stdout.writeln('=== Auto-Detected Host Capabilities ===');
  stdout.writeln('OS: ${caps.osName} | Cores: ${caps.cpuCores} | USB3: ${caps.hasUsb3} | Eth: ${caps.hasWifi6OrEthernet}');
  stdout.writeln('LAN: ${caps.lanAddresses} | USB: ${caps.usbAddresses}');
  stdout.writeln('Recommended: ${caps.summary}\n');

  final dir = Directory('/tmp/vaulty-fast-bench');
  await dir.create(recursive: true);
  stdout.writeln('=== Fast-Hash Multi-Path Benchmark (Small / Unusual / Medium / Large) ===');
  try {
    await _runCase(dir, '1KB', 1024, 1);
    await _runCase(dir, '333KB', 341013, 4);
    await _runCase(dir, '7.3MB', 7654321, 4);
    await _runCase(dir, '50MB', 50 * 1024 * 1024, 4);
    await _runCase(dir, '250MB', 250 * 1024 * 1024, 4);
    await _runCase(dir, '1.1GB', 1126 * 1024 * 1024, 4);
  } finally {
    await dir.delete(recursive: true);
  }
  stdout.writeln('=== Complete & Cleaned Up ===');
}
