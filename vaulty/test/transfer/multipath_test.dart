import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:vaulty/features/transfer/data/chunk_disk_io.dart';
import 'package:vaulty/features/transfer/data/transfer_crypto.dart';
import 'package:vaulty/features/transfer/domain/pairing_token.dart';
import 'package:vaulty/features/transfer/domain/transfer_framing.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/dynamic_scheduler.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

void main() {
  test('FrameDecoder handles partial reads and coalesced frames', () {
    final f1 = TransferFrame(
      type: FrameType.ping,
      nonce: Uint8List(12)..[0] = 1,
      payload: Uint8List.fromList([1, 2, 3, 4]),
    );
    final f2 = TransferFrame(
      type: FrameType.pong,
      nonce: Uint8List(12)..[0] = 2,
      payload: Uint8List.fromList([9, 8, 7]),
    );
    final combined = Uint8List.fromList([...f1.encode(), ...f2.encode()]);
    final decoder = FrameDecoder();
    final received = <TransferFrame>[];
    // Feed byte-by-byte to stress partial TCP buffering.
    for (var i = 0; i < combined.length; i++) {
      decoder.add(Uint8List.sublistView(combined, i, i + 1));
      received.addAll(decoder.takeFrames());
    }
    expect(received.length, 2);
    expect(received[0].type, FrameType.ping);
    expect(received[0].payload, [1, 2, 3, 4]);
    expect(received[1].type, FrameType.pong);
    expect(received[1].payload, [9, 8, 7]);
  });

  test('FrameDecoder rejects invalid magic bytes', () {
    final decoder = FrameDecoder()..add(Uint8List(32));
    expect(decoder.takeFrames, throwsFormatException);
  });

  test('TransferCrypto derives matching SAS PIN and seals/opens frames', () async {
    final aliceKp = await TransferCrypto.generateKeyPair();
    final bobKp = await TransferCrypto.generateKeyPair();
    final alice = await TransferCrypto.derive(
      localPair: aliceKp,
      remotePublicKeyBytes: await TransferCrypto.exportPublicKey(bobKp),
    );
    final bob = await TransferCrypto.derive(
      localPair: bobKp,
      remotePublicKeyBytes: await TransferCrypto.exportPublicKey(aliceKp),
    );
    expect(alice.pairingPin, bob.pairingPin);
    expect(alice.pairingPin.length, 6);

    final nonce = TransferCrypto.buildNonce(linkId: 3, counter: 42, isSender: true);
    final plain = Uint8List.fromList(List.generate(2048, (i) => i % 256));
    final sealed = await alice.seal(
      plaintext: plain,
      nonce: nonce,
      frameTypeCode: FrameType.chunk.code,
    );
    final opened = await bob.open(
      ciphertextWithTag: sealed,
      nonce: nonce,
      frameTypeCode: FrameType.chunk.code,
    );
    expect(opened, plain);

    // Tampered ciphertext must fail authentication.
    sealed[0] ^= 0xFF;
    expect(
      () => bob.open(
        ciphertextWithTag: sealed,
        nonce: nonce,
        frameTypeCode: FrameType.chunk.code,
      ),
      throwsA(isA<Object>()),
    );
  });

  test('Nonces are strictly unique across parallel links', () {
    final seen = <String>{};
    for (var linkId = 1; linkId <= 8; linkId++) {
      for (var counter = 1; counter <= 25; counter++) {
        final s = TransferCrypto.buildNonce(
          linkId: linkId,
          counter: counter,
          isSender: true,
        );
        final r = TransferCrypto.buildNonce(
          linkId: linkId,
          counter: counter,
          isSender: false,
        );
        expect(seen.add(s.join(',')), isTrue);
        expect(seen.add(r.join(',')), isTrue);
      }
    }
  });

  test('ChunkBitmask persists atomically and reports missing chunks', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-bitmask-');
    try {
      final cp = File('${dir.path}/state.vaulty-xfer');
      const manifest = TransferManifest(
        transferId: 't1',
        fileName: 'sample.bin',
        sizeBytes: 1024 * 1024,
        chunkSize: 256 * 1024,
        totalChunks: 4,
        wholeFileSha256: 'abc',
        chunkHashes: ['h0', 'h1', 'h2', 'h3'],
        createdAtMs: 1,
      );
      final bm = ChunkBitmask(4)
        ..set(0)
        ..set(2);
      await ChunkDiskIO.saveCheckpoint(cp, manifest, bm);
      final loaded = await ChunkDiskIO.loadCheckpoint(cp);
      expect(loaded, isNotNull);
      expect(loaded!.$2.missingIndices(), [1, 3]);
      expect(loaded.$2.completedCount, 2);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('DynamicScheduler assigns to fastest link and hedges stragglers', () {
    final scheduler = DynamicScheduler(
      totalChunks: 2,
      chunkLength: (_) => 1024 * 1024,
      maxInFlightBytes: 8 * 1024 * 1024,
    );
    // Slow link (0.5 MB/s) & fast link (40 MB/s).
    scheduler.registerLink(
      const LinkMetrics(
        linkId: 1,
        medium: TransferMedium.bluetooth,
        speedBps: 500 * 1024,
        rttMs: 80,
      ),
    );
    scheduler.registerLink(
      const LinkMetrics(
        linkId: 2,
        medium: TransferMedium.wifi,
        speedBps: 40 * 1024 * 1024,
        rttMs: 5,
      ),
    );
    final dispatches = scheduler.pollDispatches();
    expect(dispatches.isNotEmpty, isTrue);
    expect(dispatches.first.linkId, 2); // fastest link picked first

    // Simulate slow link losing a chunk -> penalty increases and chunk re-queues.
    scheduler.markFailed(dispatches.first.chunkIndex, 1);
    expect(scheduler.retriedCount, 0); // still in-flight on link 2
    scheduler.updateLinkState(2, LinkState.closed);
    expect(scheduler.pendingCount, greaterThan(0));
  });

  test('End-to-end 4-link encrypted TCP loopback transfer matches SHA-256', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-e2e-');
    try {
      final rand = Random(42);
      final payload = Uint8List.fromList(
        List.generate(3 * 1024 * 1024 + 12345, (_) => rand.nextInt(256)),
      );
      final srcFile = File('${dir.path}/source.bin');
      await srcFile.writeAsBytes(payload);
      final expectedHash = ChunkDiskIO.sha256Hex(payload);

      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serverLinks = <TransferLink>[];
      final clientLinks = <TransferLink>[];

      final acceptSub = server.listen((sock) {
        serverLinks.add(
          TcpTransferLink(
            id: serverLinks.length + 1,
            medium: serverLinks.isEmpty
                ? TransferMedium.usb
                : TransferMedium.wifi,
            socket: sock,
          ),
        );
      });

      for (var i = 1; i <= 4; i++) {
        clientLinks.add(
          await TcpTransferLink.connect(
            id: i,
            medium: i == 1 ? TransferMedium.usb : TransferMedium.wifi,
            host: '127.0.0.1',
            port: server.port,
          ),
        );
      }
      while (serverLinks.length < 4) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      final senderKp = await TransferCrypto.generateKeyPair();
      final receiverKp = await TransferCrypto.generateKeyPair();
      final senderCrypto = await TransferCrypto.derive(
        localPair: senderKp,
        remotePublicKeyBytes: await TransferCrypto.exportPublicKey(receiverKp),
      );
      final receiverCrypto = await TransferCrypto.derive(
        localPair: receiverKp,
        remotePublicKeyBytes: await TransferCrypto.exportPublicKey(senderKp),
      );

      final receiverFuture = MultiPathEngine().receiveFile(
        outputDir: outDir,
        links: serverLinks,
        crypto: receiverCrypto,
      );
      final senderSnap = await MultiPathEngine().sendFile(
        file: srcFile,
        links: clientLinks,
        crypto: senderCrypto,
      );
      final receiverSnap = await receiverFuture;

      expect(senderSnap.state, TransferState.completed);
      expect(receiverSnap.state, TransferState.completed);
      final receivedFile = File('${outDir.path}/source.bin');
      expect(await ChunkDiskIO.verifyWholeFile(receivedFile, expectedHash), isTrue);

      for (final l in [...clientLinks, ...serverLinks]) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Dynamic attachReceiverLink + approval handshake transfers all chunks', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-attach-');
    try {
      final rand = Random(99);
      final payload = Uint8List.fromList(
        List.generate(2 * 1024 * 1024 + 54321, (_) => rand.nextInt(256)),
      );
      final srcFile = File('${dir.path}/lan_test.bin');
      await srcFile.writeAsBytes(payload);
      final expectedHash = ChunkDiskIO.sha256Hex(payload);

      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final clientLinks = <TransferLink>[];
      final serverLinks = <TransferLink>[];
      MultiPathEngine? receiverEngine;
      Future<TransferSnapshot>? receiverFuture;
      TransferManifest? approvalSeen;

      final acceptSub = server.listen((sock) {
        final link = TcpTransferLink(
          id: serverLinks.length + 1,
          medium: TransferMedium.wifi,
          socket: sock,
        );
        serverLinks.add(link);
        if (receiverEngine == null) {
          receiverEngine = MultiPathEngine();
          receiverFuture = receiverEngine!.receiveFile(
            outputDir: outDir,
            links: [link],
            onApprovalRequest: (manifest) async {
              approvalSeen = manifest;
              return true;
            },
          );
        } else {
          // Simulate real LAN timing: sockets #2..#4 arrive AFTER receiveFile started.
          receiverEngine!.attachReceiverLink(link);
        }
      });

      for (var i = 1; i <= 4; i++) {
        clientLinks.add(
          await TcpTransferLink.connect(
            id: i,
            medium: TransferMedium.wifi,
            host: '127.0.0.1',
            port: server.port,
          ),
        );
        if (i == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      final senderSnap = await MultiPathEngine().sendFile(
        file: srcFile,
        links: clientLinks,
        waitForApproval: true,
        senderName: 'Test-Phone',
        estimatedMaxMbps: 42.0,
      );
      final receiverSnap = await receiverFuture!;

      expect(approvalSeen, isNotNull);
      expect(approvalSeen!.senderName, 'Test-Phone');
      expect(approvalSeen!.fileName, 'lan_test.bin');
      expect(senderSnap.state, TransferState.completed);
      expect(receiverSnap.state, TransferState.completed);
      expect(
        await ChunkDiskIO.verifyWholeFile(
          File('${outDir.path}/lan_test.bin'),
          expectedHash,
        ),
        isTrue,
      );

      for (final l in [...clientLinks, ...serverLinks]) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Receiver decline aborts transfer cleanly with declined state', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-decline-');
    try {
      final srcFile = File('${dir.path}/secret.bin');
      await srcFile.writeAsBytes(Uint8List(128 * 1024));
      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serverLinks = <TransferLink>[];
      Future<TransferSnapshot>? receiverFuture;

      final acceptSub = server.listen((sock) {
        final link = TcpTransferLink(
          id: 1,
          medium: TransferMedium.wifi,
          socket: sock,
        );
        serverLinks.add(link);
        receiverFuture = MultiPathEngine().receiveFile(
          outputDir: outDir,
          links: [link],
          onApprovalRequest: (_) async => false,
        );
      });

      final clientLink = await TcpTransferLink.connect(
        id: 1,
        medium: TransferMedium.wifi,
        host: '127.0.0.1',
        port: server.port,
      );

      final senderSnap = await MultiPathEngine().sendFile(
        file: srcFile,
        links: [clientLink],
        waitForApproval: true,
        senderName: 'Sender-PC',
      );
      final receiverSnap = await receiverFuture!;

      expect(senderSnap.state, TransferState.declined);
      expect(receiverSnap.state, TransferState.declined);
      expect(File('${outDir.path}/secret.bin').existsSync(), isFalse);

      await clientLink.close();
      for (final l in serverLinks) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Auto HELLO/PAIR_OK X25519 handshake matches PIN and COMPLETE_ACK', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-autoauth-');
    try {
      final rand = Random(123);
      final payload = Uint8List.fromList(
        List.generate(2 * 1024 * 1024 + 999, (_) => rand.nextInt(256)),
      );
      final srcFile = File('${dir.path}/secure.bin');
      await srcFile.writeAsBytes(payload);
      final expectedHash = ChunkDiskIO.sha256Hex(payload);

      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serverLinks = <TransferLink>[];
      final clientLinks = <TransferLink>[];
      MultiPathEngine? recvEngine;
      Future<TransferSnapshot>? recvFuture;

      final acceptSub = server.listen((sock) {
        final link = TcpTransferLink(
          id: serverLinks.length + 1,
          medium: TransferMedium.wifi,
          socket: sock,
        );
        serverLinks.add(link);
        if (recvEngine == null) {
          recvEngine = MultiPathEngine();
          recvFuture = recvEngine!.receiveFile(
            outputDir: outDir,
            links: [link],
            enableEncryption: true,
            onApprovalRequest: (_) async => true,
          );
        } else {
          recvEngine!.attachReceiverLink(link);
        }
      });

      for (var i = 1; i <= 4; i++) {
        clientLinks.add(
          await TcpTransferLink.connect(
            id: i,
            medium: TransferMedium.wifi,
            host: '127.0.0.1',
            port: server.port,
          ),
        );
      }

      final sendEngine = MultiPathEngine();
      final sendSnap = await sendEngine.sendFile(
        file: srcFile,
        links: clientLinks,
        enableEncryption: true,
        waitForApproval: true,
        senderName: 'Zorin-OS',
      );
      final recvSnap = await recvFuture!;

      expect(sendSnap.state, TransferState.completed);
      expect(recvSnap.state, TransferState.completed);
      expect(sendSnap.pairingPin, isNotNull);
      expect(sendSnap.pairingPin!.length, 6);
      expect(sendSnap.pairingPin, recvSnap.pairingPin);
      expect(
        await ChunkDiskIO.verifyWholeFile(
          File('${outDir.path}/secure.bin'),
          expectedHash,
        ),
        isTrue,
      );

      for (final l in [...clientLinks, ...serverLinks]) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('PairingToken round-trips and enforces expiration', () {
    final token = PairingToken.create(
      host: '192.168.31.138',
      port: 45789,
      deviceName: 'Zorin-OS',
    );
    expect(token.isExpired, isFalse);
    final parsed = PairingToken.tryParse(token.toUriString());
    expect(parsed, isNotNull);
    expect(parsed!.host, '192.168.31.138');
    expect(parsed.port, 45789);
    expect(parsed.sessionId, token.sessionId);

    final expired = PairingToken.create(
      host: '192.168.31.138',
      port: 45789,
      ttl: const Duration(milliseconds: -1000),
    );
    expect(expired.isExpired, isTrue);
    expect(PairingToken.tryParse('https://example.com'), isNull);
  });

  test('Turbo mode + autoCompress transfers compressible file losslessly with PIN', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-turbo-');
    try {
      // Highly compressible 8 MB structured log/JSON payload.
      final block = List.generate(4096, (i) => (i % 16) + 65);
      final payload = Uint8List(8 * 1024 * 1024);
      for (var off = 0; off < payload.length; off += block.length) {
        payload.setRange(off, off + block.length, block);
      }
      final srcFile = File('${dir.path}/server.log');
      await srcFile.writeAsBytes(payload);
      final expectedHash = ChunkDiskIO.sha256Hex(payload);

      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final serverLinks = <TransferLink>[];
      final clientLinks = <TransferLink>[];
      MultiPathEngine? recvEngine;
      Future<TransferSnapshot>? recvFuture;

      final acceptSub = server.listen((sock) {
        final link = TcpTransferLink(
          id: serverLinks.length + 1,
          medium: TransferMedium.usb,
          socket: sock,
        );
        serverLinks.add(link);
        if (recvEngine == null) {
          recvEngine = MultiPathEngine();
          recvFuture = recvEngine!.receiveFile(
            outputDir: outDir,
            links: [link],
            enableEncryption: true,
            onApprovalRequest: (_) async => true,
          );
        } else {
          recvEngine!.attachReceiverLink(link);
        }
      });

      for (var i = 1; i <= 4; i++) {
        clientLinks.add(
          await TcpTransferLink.connect(
            id: i,
            medium: TransferMedium.usb,
            host: '127.0.0.1',
            port: server.port,
          ),
        );
      }

      final sendSnap = await MultiPathEngine().sendFile(
        file: srcFile,
        links: clientLinks,
        enableEncryption: true,
        encryptChunks: false, // Turbo wire speed
        autoCompress: true,
        waitForApproval: true,
        senderName: 'Zorin-OS',
      );
      final recvSnap = await recvFuture!;

      expect(sendSnap.state, TransferState.completed);
      expect(recvSnap.state, TransferState.completed);
      expect(sendSnap.pairingPin, recvSnap.pairingPin);
      expect(
        await ChunkDiskIO.verifyWholeFile(
          File('${outDir.path}/server.log'),
          expectedHash,
        ),
        isTrue,
      );

      for (final l in [...clientLinks, ...serverLinks]) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('DynamicScheduler avoids duplicate rescue storm while ACKs are flowing', () {
    final base = DateTime(2026, 12, 31, 15, 0, 0);
    final scheduler = DynamicScheduler(
      totalChunks: 2,
      chunkLength: (_) => 1024 * 1024,
      maxInFlightBytes: 2 * 1024 * 1024,
    );
    scheduler.registerLink(
      const LinkMetrics(
        linkId: 1,
        medium: TransferMedium.wifi,
        speedBps: 2 * 1024 * 1024,
        rttMs: 25,
      ),
    );
    final initial = scheduler.pollDispatches(now: base);
    expect(initial.length, 2);

    // Chunk 0 ACKed 500 ms before t=7s -> global idle is only 500 ms -> NO duplicate rescue!
    scheduler.markAcked(0, 1, now: base.add(const Duration(milliseconds: 6500)));
    final whileFlowing = scheduler.pollDispatches(
      now: base.add(const Duration(seconds: 7)),
    );
    expect(whileFlowing.where((d) => d.isHedge), isEmpty);

    // Now simulate true silence (>6s chunk age AND >3s global idle) -> rescues chunk 1 ONCE!
    final whenStalled = scheduler.pollDispatches(
      now: base.add(const Duration(seconds: 10)),
    );
    expect(whenStalled.length, 1);
    expect(whenStalled.first.chunkIndex, 1);
    expect(whenStalled.first.isHedge, isTrue);
  });

  test('Cancelling during waitingApproval resolves immediately on both peers', () async {
    final dir = await Directory.systemTemp.createTemp('vaulty-cancel-');
    try {
      final srcFile = File('${dir.path}/cancel_me.bin');
      await srcFile.writeAsBytes(Uint8List(512 * 1024));
      final outDir = Directory('${dir.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      Future<TransferSnapshot>? recvFuture;
      final approvalSeen = Completer<void>();
      final serverLinks = <TransferLink>[];

      final acceptSub = server.listen((sock) {
        final link = TcpTransferLink(
          id: 1,
          medium: TransferMedium.wifi,
          socket: sock,
        );
        serverLinks.add(link);
        recvFuture = MultiPathEngine().receiveFile(
          outputDir: outDir,
          links: [link],
          onApprovalRequest: (_) async {
            if (!approvalSeen.isCompleted) approvalSeen.complete();
            // Simulate user sitting on the approval dialog indefinitely.
            await Future<void>.delayed(const Duration(seconds: 30));
            return true;
          },
        );
      });

      final clientLink = await TcpTransferLink.connect(
        id: 1,
        medium: TransferMedium.wifi,
        host: '127.0.0.1',
        port: server.port,
      );
      final sendEngine = MultiPathEngine();
      final sw = Stopwatch()..start();
      final sendFuture = sendEngine.sendFile(
        file: srcFile,
        links: [clientLink],
        waitForApproval: true,
        senderName: 'Cancel-Test',
      );
      await approvalSeen.future.timeout(const Duration(seconds: 5));
      sendEngine.cancel();

      final sendSnap = await sendFuture.timeout(const Duration(seconds: 3));
      final recvSnap = await recvFuture!.timeout(const Duration(seconds: 3));
      sw.stop();

      expect(sendSnap.state, TransferState.cancelled);
      expect(recvSnap.state, TransferState.cancelled);
      expect(sw.elapsed.inSeconds, lessThan(5));

      await clientLink.close();
      for (final l in serverLinks) {
        await l.close();
      }
      await acceptSub.cancel();
      await server.close();
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
