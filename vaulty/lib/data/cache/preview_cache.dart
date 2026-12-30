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
  int _maxBytes = 16 * 1024 * 1024; // 16 MB memory budget (tuned for 2-3 GB RAM)
  int _maxDiskBytes = 128 * 1024 * 1024; // 128 MB default persistent disk budget

  int get totalBytes => _totalBytes;
  int get maxBytes => _maxBytes;

  void configure({required int maxCacheMb}) {
    // Keep memory footprint lean (~1/12th, capped 8-32 MB) while disk keeps full persistence.
    final memDerived = (maxCacheMb * 1024 * 1024) ~/ 12;
    _maxBytes = memDerived.clamp(8 * 1024 * 1024, 32 * 1024 * 1024);
    _maxDiskBytes = ((maxCacheMb * 1024 * 1024) ~/ 2).clamp(
      32 * 1024 * 1024,
      512 * 1024 * 1024,
    );
    _evict();
  }

  /// Drops in-memory entries on OS low-memory signals while keeping disk cache intact.
  void trimMemory() {
    if (_entries.isEmpty) return;
    _entries.clear();
    _totalBytes = 0;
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
