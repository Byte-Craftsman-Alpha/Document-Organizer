import 'dart:io';
import 'package:vaulty/features/transfer/data/lan_discovery.dart';
import 'package:vaulty/features/transfer/domain/capability_detector.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

/// Cross-platform desktop receiver CLI (works on Linux & Windows with zero GUI deps).
/// Run from `vaulty/` with: `dart run tool/vaulty_receiver.dart [output_dir]`
Future<void> main(List<String> args) async {
  final outPath = args.isNotEmpty
      ? args.first
      : '${Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.'}/Downloads/VaultyReceived';
  final outDir = Directory(outPath);
  await outDir.create(recursive: true);

  final server = await ServerSocket.bind(
    InternetAddress.anyIPv4,
    LanDiscovery.defaultTransferPort,
    shared: true,
  );
  final caps = await CapabilityDetector.detect();
  final discovery = LanDiscovery();
  await discovery.start(
    localId: 'desktop-${Platform.localHostname}',
    localName: '${Platform.localHostname} (Desktop)',
    transferPort: server.port,
    mediums: const {TransferMedium.wifi, TransferMedium.usb},
    isReceiving: true,
    maxEstimatedMbps: caps.estimatedMaxMbps,
    hasUsb3: caps.hasUsb3,
    cpuCores: caps.cpuCores,
  );

  stdout.writeln(
    'Vaulty Desktop Receiver ready on port ${server.port} (advertising on Wi-Fi LAN)...',
  );
  stdout.writeln('Capabilities: ${caps.summary}');
  stdout.writeln('Saving received files to: ${outDir.path}');
  stdout.writeln('Press Ctrl+C to stop.\n');

  final links = <TransferLink>[];
  var nextId = 1;
  await for (final socket in server) {
    final medium = socket.address.address == '127.0.0.1'
        ? TransferMedium.usb
        : TransferMedium.wifi;
    links.add(
      TcpTransferLink(id: nextId++, medium: medium, socket: socket),
    );
    stdout.writeln(
      'Connected link #${nextId - 1} (${medium.label}) from ${socket.remoteAddress.address}',
    );
    if (links.length == 1) {
      MultiPathEngine(
        onSnapshot: (s) {
          final pct = (s.progress * 100).toStringAsFixed(1);
          final mbps = (s.aggregateSpeedBps / (1024 * 1024)).toStringAsFixed(1);
          stdout.write(
            '\r[${s.state.name}] ${s.fileName ?? '...'} $pct% (${s.completedChunks}/${s.totalChunks} chunks, $mbps MB/s)   ',
          );
          if (s.state == TransferState.completed ||
              s.state == TransferState.failed) {
            stdout.writeln(
              '\nDone: ${s.state.name} ${s.outputPath ?? s.error ?? ''}',
            );
            links.clear();
          }
        },
      ).receiveFile(outputDir: outDir, links: links);
    }
  }
}
