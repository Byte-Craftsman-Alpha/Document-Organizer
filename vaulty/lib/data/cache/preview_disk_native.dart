import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const _thumbChannel = MethodChannel('app.vaulty/incoming');

Future<Uint8List> _compactPreview(Uint8List bytes) async {
  // Only downscale large raw images (> 200 KB) on Android; preserves small files verbatim.
  if (!Platform.isAndroid || bytes.length < 200 * 1024) return bytes;
  try {
    final compact = await _thumbChannel.invokeMethod<Uint8List>(
      'downscaleImage',
      {'bytes': bytes, 'maxDim': 640},
    );
    if (compact != null && compact.isNotEmpty && compact.length < bytes.length) {
      return compact;
    }
  } catch (_) {}
  return bytes;
}

Future<Directory> _previewDir() async {
  final root = await getApplicationSupportDirectory();
  return Directory('${root.path}/vaulty-previews');
}

String _diskName(String key) => sha256.convert(utf8.encode(key)).toString();

Future<Uint8List?> readPreviewDisk(String key) async {
  try {
    final dir = await _previewDir();
    final file = File('${dir.path}/${_diskName(key)}');
    if (!await file.exists()) return null;
    await file.setLastModified(DateTime.now());
    return await file.readAsBytes();
  } catch (_) {
    return null;
  }
}

Future<void> writePreviewDisk(
  String key,
  Uint8List bytes, {
  required int maxDiskBytes,
}) async {
  try {
    final toSave = await _compactPreview(bytes);
    final dir = await _previewDir();
    await dir.create(recursive: true);
    final file = File('${dir.path}/${_diskName(key)}');
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(toSave, flush: true);
    await tmp.rename(file.path);

    // LRU evict oldest previews if total exceeds budget.
    final entries = <(File, FileStat)>[];
    await for (final entity in dir.list()) {
      if (entity is File && !entity.path.endsWith('.tmp')) {
        entries.add((entity, await entity.stat()));
      }
    }
    var total = entries.fold<int>(0, (s, e) => s + e.$2.size);
    if (total > maxDiskBytes) {
      entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final e in entries) {
        if (total <= maxDiskBytes) break;
        await e.$1.delete();
        total -= e.$2.size;
      }
    }
  } catch (_) {}
}

Future<void> removePreviewDisk(String key) async {
  try {
    final dir = await _previewDir();
    final file = File('${dir.path}/${_diskName(key)}');
    if (await file.exists()) await file.delete();
  } catch (_) {}
}

Future<void> clearPreviewDisk() async {
  try {
    final dir = await _previewDir();
    if (await dir.exists()) await dir.delete(recursive: true);
  } catch (_) {}
}
