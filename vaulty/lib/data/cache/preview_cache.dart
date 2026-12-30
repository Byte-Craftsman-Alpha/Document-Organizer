import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/widgets.dart';
import 'preview_disk.dart';

/// Fast two-tier LRU preview cache (in-memory + persistent disk across restarts).
/// Keyed by document id + version (modifiedAt/size) so it re-fetches only on change.
class PreviewCache {
  PreviewCache._();
  static final instance = PreviewCache._();

  final _entries = <String, Uint8List>{};
  final _pendingDisk = <String, Future<Uint8List?>>{};
  final revision = ValueNotifier<int>(0);
  int _totalBytes = 0;
  int _maxBytes = 24 * 1024 * 1024; // 24 MB default memory budget for 4 GB RAM
  int _maxDiskBytes = 128 * 1024 * 1024; // 128 MB default persistent disk budget

  int get totalBytes => _totalBytes;
  int get maxBytes => _maxBytes;

  void configure({required int maxCacheMb}) {
    // Allocate ~1/8th in memory (capped 12-48 MB) and 50% on disk for persistent previews.
    final memDerived = (maxCacheMb * 1024 * 1024) ~/ 8;
    _maxBytes = memDerived.clamp(12 * 1024 * 1024, 48 * 1024 * 1024);
    _maxDiskBytes = ((maxCacheMb * 1024 * 1024) ~/ 2).clamp(
      32 * 1024 * 1024,
      512 * 1024 * 1024,
    );
    _evict();
  }

  Uint8List? get(String key) {
    final value = _entries.remove(key);
    if (value != null) {
      _entries[key] = value; // move to most-recently used
    }
    return value;
  }

  /// Checks memory first; on miss, lazily loads from persistent disk cache.
  /// Returns true if bytes were loaded into memory and listeners notified.
  Future<Uint8List?> load(String key) {
    final mem = get(key);
    if (mem != null) return Future.value(mem);
    final inflight = _pendingDisk[key];
    if (inflight != null) return inflight;
    final future = readPreviewDisk(key).then((bytes) {
      _pendingDisk.remove(key);
      if (bytes != null && bytes.isNotEmpty) {
        _putMemoryOnly(key, bytes);
      }
      return bytes;
    });
    _pendingDisk[key] = future;
    return future;
  }

  void _putMemoryOnly(String key, Uint8List bytes) {
    if (bytes.length > _maxBytes ~/ 2) return;
    final prev = _entries.remove(key);
    if (prev != null) _totalBytes -= prev.length;
    _entries[key] = bytes;
    _totalBytes += bytes.length;
    _evict();
    revision.value++;
  }

  void put(String key, Uint8List bytes) {
    _putMemoryOnly(key, bytes);
    unawaited(writePreviewDisk(key, bytes, maxDiskBytes: _maxDiskBytes));
  }

  void remove(String key) {
    final prev = _entries.remove(key);
    if (prev != null) {
      _totalBytes -= prev.length;
      revision.value++;
    }
    unawaited(removePreviewDisk(key));
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
    revision.value++;
    unawaited(clearPreviewDisk());
  }

  void _evict() {
    while (_totalBytes > _maxBytes && _entries.isNotEmpty) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) _totalBytes -= removed.length;
    }
  }

  /// Computes an optimal cache pixel width matching the device DPI and rendered width.
  static int cacheWidthFor(BuildContext context, double logicalWidth) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return (logicalWidth * dpr).round().clamp(64, 1080);
  }
}
