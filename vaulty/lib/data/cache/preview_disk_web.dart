import 'dart:typed_data';

Future<Uint8List?> readPreviewDisk(String key) async => null;

Future<void> writePreviewDisk(
  String key,
  Uint8List bytes, {
  required int maxDiskBytes,
}) async {}

Future<void> removePreviewDisk(String key) async {}

Future<void> clearPreviewDisk() async {}
