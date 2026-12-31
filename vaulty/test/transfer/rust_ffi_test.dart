import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:vaulty/features/transfer/data/chunk_disk_io.dart';
import 'package:vaulty/features/transfer/data/direct_share_ffi.dart';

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

void main() {
  test('Rust FFI libraries load and accelerate chunking/hashing/compression', () {
    final ffi = DirectShareFfi.instance;
    if (Platform.isLinux && File('native/linux/libdirect_share_core.so').existsSync()) {
      expect(ffi.isNativeLoaded, isTrue);
      expect(ffi.isChunkerLoaded, isTrue);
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

    // Compression selector parity with Rust core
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

      // Streaming file chunk hashing + zero-copy offset reconstruction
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
}
