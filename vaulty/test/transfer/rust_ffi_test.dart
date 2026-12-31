import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:vaulty/features/transfer/data/chunk_disk_io.dart';
import 'package:vaulty/features/transfer/data/direct_share_ffi.dart';
import 'package:vaulty/features/transfer/domain/transfer_framing.dart';
import 'package:vaulty/features/transfer/domain/transfer_models.dart';
import 'package:vaulty/features/transfer/engine/multipath_engine.dart';
import 'package:vaulty/features/transfer/engine/transfer_transport.dart';

String _pureDartFastChunkHash(Uint8List bytes) {
  var h1 = 0x811c9dc5;
  var h2 = 0xcbf29ce4;
  final len = bytes.length;
  final bd = ByteData.sublistView(bytes);
  var i = 0;
  for (; i + 4 <= len; i += 4) {
    final w = bd.getUint32(i, Endian.little);
    h1 = ((h1 ^ w) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ (w >> 16) ^ (i & 0xFFFF)) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  for (; i < len; i++) {
    h1 = ((h1 ^ bytes[i]) * 0x01000193) & 0xFFFFFFFF;
    h2 = ((h2 ^ bytes[i]) * 0x27d4eb2d) & 0xFFFFFFFF;
  }
  return '${h1.toRadixString(16).padLeft(8, '0')}${h2.toRadixString(16).padLeft(8, '0')}';
}

Uint8List _pseudoRandom(int len) {
  final out = Uint8List(len);
  var x = 0x12345678;
  for (var i = 0; i < len; i++) {
    x = (x * 1664525 + 1013904223) & 0xFFFFFFFF;
    out[i] = (x >> 24) & 0xFF;
  }
  return out;
}

void main() {
  test('Rust FFI libraries load and accelerate chunking/hashing/compression', () {
    final ffi = DirectShareFfi.instance;
    if (Platform.isLinux && File('native/linux/libdirect_share_core.so').existsSync()) {
      expect(ffi.isNativeLoaded, isTrue);
      expect(ffi.isChunkerLoaded, isTrue);
      expect(ffi.hasLz4, isTrue);
      expect(ffi.isFullyAccelerated, isTrue);
    }

    expect(ffi.protocolVersion(), equals(1));
    expect(
      ffi.adaptiveChunkSize(fileBytes: 50 * 1024 * 1024),
      equals(1024 * 1024),
    );
    expect(
      ffi.adaptiveChunkSize(fileBytes: 500 * 1024 * 1024, availableRamMb: 512),
      equals(1024 * 1024),
    );

    if (ffi.isNativeLoaded) {
      expect(ffi.selectCompressionMode(fileName: 'movie.mp4'), equals(0));
      expect(ffi.selectCompressionMode(fileName: 'archive.zip'), equals(0));
      expect(
        ffi.selectCompressionMode(
          fileName: 'report.csv',
          logicalCores: 8,
          estThroughputMbps: 5.0,
        ),
        equals(2),
      );
      expect(
        ffi.selectCompressionMode(
          fileName: 'report.csv',
          logicalCores: 8,
          estThroughputMbps: 80.0,
        ),
        equals(1),
      );
      expect(
        ffi.selectCompressionMode(
          fileName: 'report.csv',
          logicalCores: 8,
          estThroughputMbps: 300.0,
        ),
        equals(0),
      );
    }

    // Wire-compatible hash parity (Rust vaulty_fast_chunk_hash == pure Dart)
    final samples = <Uint8List>[
      Uint8List(0),
      Uint8List.fromList([1, 2, 3]),
      Uint8List.fromList(utf8.encode('Vaulty Direct Share Rust FFI parity test!')),
      Uint8List.fromList(List<int>.generate(4099, (i) => (i * 37) & 0xFF)),
    ];
    for (final s in samples) {
      final expected = _pureDartFastChunkHash(s);
      expect(ChunkDiskIO.fastChunkHash(s), equals(expected));
      final rustHex = ffi.tryFastChunkHashHex(s);
      if (ffi.isChunkerLoaded) {
        expect(rustHex, equals(expected));
      }
    }

    if (ffi.isChunkerLoaded) {
      final data = Uint8List.fromList(utf8.encode('fnv64-check-payload'));
      final h = ffi.tryFnv64(data);
      expect(h, isNotNull);
      expect(ffi.tryVerifyFnv64(data, h!), isTrue);
      expect(ffi.tryVerifyFnv64(data, h ^ 1), isFalse);

      final tmp = Directory.systemTemp.createTempSync('vaulty_ffi_test_');
      try {
        final src = File('${tmp.path}/src.bin');
        final bytes = Uint8List.fromList(List<int>.generate(10000, (i) => i & 0xFF));
        src.writeAsBytesSync(bytes);
        final hashes = ffi.tryHashFileChunks(
          path: src.path,
          chunkSize: 4096,
          maxChunks: 8,
        );
        expect(hashes, isNotNull);
        expect(hashes!.length, equals(3));

        final dest = File('${tmp.path}/dest.bin');
        expect(
          ffi.tryReconstructChunk(
            destPath: dest.path,
            offset: 4096,
            data: Uint8List.sublistView(bytes, 4096, 8192),
          ),
          isTrue,
        );
        expect(
          ffi.tryReconstructChunk(
            destPath: dest.path,
            offset: 0,
            data: Uint8List.sublistView(bytes, 0, 4096),
          ),
          isTrue,
        );
        expect(
          ffi.tryReconstructChunk(
            destPath: dest.path,
            offset: 8192,
            data: Uint8List.sublistView(bytes, 8192),
          ),
          isTrue,
        );
        expect(dest.readAsBytesSync(), equals(bytes));
      } finally {
        tmp.deleteSync(recursive: true);
      }
    }
  });

  test('Fused LZ4 + legacy Zlib lossless round-trip & entropy bail-out', () {
    final ffi = DirectShareFfi.instance;
    final text = Uint8List.fromList(
      utf8.encode(
        '{"event":"chunk","id":42,"status":"verified","msg":"Vaulty lossless test payload"}\n' *
            16000, // ~1.3 MB highly compressible JSON
      ),
    );
    final random = _pseudoRandom(1024 * 1024); // 1 MB incompressible

    // 1. Compressible JSON uses LZ4 when peer supports it
    final swLz4 = Stopwatch()..start();
    final (wireLz4, isCompLz4, hashLz4) = ChunkDiskIO.hashAndMaybeCompress(
      text,
      tryCompress: true,
      peerSupportsLz4: true,
      estThroughputMbps: 80.0,
    );
    swLz4.stop();
    expect(isCompLz4, isTrue);
    expect(hashLz4, equals(_pureDartFastChunkHash(text)));
    expect(wireLz4.length, lessThan(text.length ~/ 4));
    if (ffi.hasLz4) {
      expect(ChunkDiskIO.isLz4Framed(wireLz4), isTrue);
    }

    final swDec = Stopwatch()..start();
    final (dec, decHash) = ChunkDiskIO.decompressAndHash(
      wireLz4,
      isCompressed: true,
      needFastHash: true,
    );
    swDec.stop();
    expect(dec, equals(text));
    expect(decHash, equals(hashLz4));

    // 2. Legacy Zlib compatibility (peerSupportsLz4: false)
    final (wireZ, isCompZ, hashZ) = ChunkDiskIO.hashAndMaybeCompress(
      text,
      tryCompress: true,
      peerSupportsLz4: false,
      estThroughputMbps: 50.0,
    );
    expect(isCompZ, isTrue);
    expect(ChunkDiskIO.isLz4Framed(wireZ), isFalse);
    final (decZ, decZHash) = ChunkDiskIO.decompressAndHash(
      wireZ,
      isCompressed: true,
      needFastHash: true,
    );
    expect(decZ, equals(text));
    expect(decZHash, equals(hashZ));

    // 3. Entropy bail-out skips random/encrypted payloads cleanly
    final swRnd = Stopwatch()..start();
    final (wireRnd, isCompRnd, hashRnd) = ChunkDiskIO.hashAndMaybeCompress(
      random,
      tryCompress: true,
      peerSupportsLz4: true,
      estThroughputMbps: 80.0,
    );
    swRnd.stop();
    expect(isCompRnd, isFalse);
    expect(wireRnd.length, equals(random.length));
    expect(hashRnd, equals(_pureDartFastChunkHash(random)));

    final lz4CompMb = (text.length / (1024 * 1024)) / (swLz4.elapsedMicroseconds / 1e6);
    final lz4DecMb = (text.length / (1024 * 1024)) / (swDec.elapsedMicroseconds / 1e6);
    final rndSkipUs = swRnd.elapsedMicroseconds;
    // ignore: avoid_print
    print(
      'BENCH compression: ${text.length} B -> LZ4 ${wireLz4.length} B (${(text.length / wireLz4.length).toStringAsFixed(1)}x) '
      'comp=${lz4CompMb.toStringAsFixed(0)} MB/s decomp=${lz4DecMb.toStringAsFixed(0)} MB/s | '
      'Zlib ${wireZ.length} B (${(text.length / wireZ.length).toStringAsFixed(1)}x) | '
      '1MB entropy-skip=${rndSkipUs}us',
    );
  });

  test('FrameDecoder handles 8 MB chunk in 16 KB slices in O(N) time', () {
    final payload = Uint8List(8 * 1024 * 1024);
    for (var i = 0; i < payload.length; i += 4096) {
      payload[i] = (i >> 12) & 0xFF;
    }
    final frame = TransferFrame(
      type: FrameType.chunk,
      nonce: Uint8List(12),
      payload: payload,
    ).encode();

    final decoder = FrameDecoder();
    final sw = Stopwatch()..start();
    final out = <TransferFrame>[];
    const step = 16 * 1024;
    for (var off = 0; off < frame.length; off += step) {
      final end = (off + step).clamp(0, frame.length);
      decoder.add(Uint8List.sublistView(frame, off, end));
      out.addAll(decoder.takeFrames());
    }
    sw.stop();
    expect(out.length, equals(1));
    expect(out.first.payload.length, equals(payload.length));
    expect(out.first.payload[4096 * 100], equals(100));
    expect(decoder.bufferedBytes, equals(0));
    // ignore: avoid_print
    print('BENCH FrameDecoder 8MB in 16KB slices: ${sw.elapsedMilliseconds} ms');
  });

  test('4-link 32 MB loopback transfer (Rust LZ4 + parallel pump)', () async {
    final tmp = await Directory.systemTemp.createTemp('vaulty_bench_32m_');
    try {
      final src = File('${tmp.path}/dataset.json');
      final block = utf8.encode(
        '{"vaulty":"bench","seq":1,"payload":"fast-lossless-transfer-data-row"}\n',
      );
      final raf = await src.open(mode: FileMode.write);
      final chunk = Uint8List(1024 * 1024);
      for (var off = 0; off + block.length <= chunk.length; off += block.length) {
        chunk.setRange(off, off + block.length, block);
      }
      for (var i = 0; i < 32; i++) {
        await raf.writeFrom(chunk);
      }
      await raf.close();
      final srcSize = await src.length();
      final srcBytes = await src.readAsBytes();
      final srcHash = ChunkDiskIO.sha256Hex(srcBytes);

      final outDir = Directory('${tmp.path}/out');
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final recvEngine = MultiPathEngine();
      final recvDone = Completer<TransferSnapshot>();
      var nextRecvId = 1;
      server.listen((sock) {
        final link = TcpTransferLink(
          id: nextRecvId++,
          medium: TransferMedium.usb,
          socket: sock,
        );
        if (nextRecvId == 2) {
          recvEngine
              .receiveFile(
                outputDir: outDir,
                links: [link],
                enableEncryption: true,
              )
              .then(recvDone.complete);
        } else {
          recvEngine.attachReceiverLink(link);
        }
      });

      final clientLinks = <TransferLink>[];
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

      final sendEngine = MultiPathEngine();
      final sw = Stopwatch()..start();
      final sendSnap = await sendEngine.sendFile(
        file: src,
        links: clientLinks,
        enableEncryption: true,
        encryptChunks: false,
        autoCompress: true,
        maxInFlightBytes: 32 * 1024 * 1024,
        estimatedMaxMbps: 150.0,
      );
      final recvSnap = await recvDone.future;
      sw.stop();

      expect(sendSnap.state, equals(TransferState.completed));
      expect(recvSnap.state, equals(TransferState.completed));
      final outHash = ChunkDiskIO.sha256Hex(
        await File(recvSnap.outputPath!).readAsBytes(),
      );
      expect(outHash, equals(srcHash));
      final mbps = (srcSize / (1024 * 1024)) / (sw.elapsedMilliseconds / 1000.0);
      // ignore: avoid_print
      print(
        'BENCH 4-link 32MB JSON loopback (X25519 + Rust LZ4 + O(N) decoder): '
        '${sw.elapsedMilliseconds} ms -> ${mbps.toStringAsFixed(1)} MB/s effective | '
        'retries=${sendSnap.retriedChunks} hedges=${sendSnap.hedgedChunks}',
      );

      for (final l in clientLinks) {
        await l.close();
      }
      await server.close();
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
