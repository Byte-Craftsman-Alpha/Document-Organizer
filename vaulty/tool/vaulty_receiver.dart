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
  await discovery.startReceivingBeacon(
    localId: 'desktop-${Platform.localHostname}',
    localName: '${Platform.localHostname} (Desktop)',
    transferPort: server.port,
    mediums: const {TransferMedium.wifi, TransferMedium.usb},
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

  MultiPathEngine? activeEngine;
  var nextId = 1;
  await for (final socket in server) {
    final medium = socket.address.address == '127.0.0.1'
        ? TransferMedium.usb
        : TransferMedium.wifi;
    final link = TcpTransferLink(
      id: nextId++,
      medium: medium,
      socket: socket,
    );
    stdout.writeln(
      'Connected link #${link.id} (${medium.label}) from ${socket.remoteAddress.address}',
    );
    if (activeEngine != null) {
      // Attach sockets #2..N dynamically to the active receive session!
      activeEngine!.attachReceiverLink(link);
      continue;
    }

    final engine = MultiPathEngine(
      onSnapshot: (s) {
        final pct = (s.progress * 100).toStringAsFixed(1);
        final mbps = (s.aggregateSpeedBps / (1024 * 1024)).toStringAsFixed(1);
        stdout.write(
          '\r[${s.state.name}] ${s.fileName ?? '...'} $pct% (${s.completedChunks}/${s.totalChunks} chunks, $mbps MB/s)   ',
        );
        if (s.state == TransferState.completed ||
            s.state == TransferState.failed ||
            s.state == TransferState.declined) {
          stdout.writeln(
            '\nDone: ${s.state.name} ${s.outputPath ?? s.error ?? ''}',
          );
        }
      },
    );
    activeEngine = engine;
    engine
        .receiveFile(
          outputDir: outDir,
          links: [link],
          enableEncryption: true,
          onApprovalRequest: (manifest) async {
            stdout.writeln(
              '\nAuto-accepting incoming file: ${manifest.fileName} (${manifest.sizeBytes} bytes) from ${manifest.senderName ?? 'peer'}',
            );
            return true;
          },
        )
        .whenComplete(() {
          if (identical(activeEngine, engine)) {
            activeEngine = null;
          }
        });
  }
}
