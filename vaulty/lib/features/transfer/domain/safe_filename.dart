import 'dart:convert';
import 'dart:io';

/// Cross-platform filename sanitizer protecting Linux, Windows, and Android
/// filesystems against path traversal, reserved names, and unsafe characters.
/// Mirrors `direct_share_core/crates/core/src/integrity.rs`.
class SafeFilename {
  static const _windowsReserved = <String>{
    'CON', 'PRN', 'AUX', 'NUL',
    'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
    'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
  };

  static final _forbidden = RegExp(r'[<>:"/\\|?*\x00-\x1F]');

  /// Sanitizes an untrusted remote filename so it can never escape `outputDir`.
  static String sanitize(String raw) {
    final normalized = raw.replaceAll('\\', '/');
    var leaf = normalized.split('/').last.trim();
    leaf = leaf.replaceAll(_forbidden, '_').trim();
    while (leaf.endsWith('.')) {
      leaf = leaf.substring(0, leaf.length - 1).trim();
    }
    if (leaf.isEmpty || leaf == '.' || leaf == '..') {
      leaf = 'vaulty_received_file';
    }
    final stem = leaf.split('.').first.toUpperCase();
    if (_windowsReserved.contains(stem)) {
      leaf = '_$leaf';
    }
    // Enforce <= 240 UTF-8 bytes without splitting multi-byte sequences.
    while (utf8.encode(leaf).length > 240 && leaf.isNotEmpty) {
      leaf = leaf.substring(0, leaf.length - 1);
    }
    return leaf.isEmpty ? 'vaulty_received_file' : leaf;
  }

  /// Resolves a non-colliding file path inside [dir] without overwriting.
  static Future<File> uniqueFile(Directory dir, String rawName) async {
    final safe = sanitize(rawName);
    var candidate = File('${dir.path}${Platform.pathSeparator}$safe');
    if (!await candidate.exists()) return candidate;

    final dot = safe.lastIndexOf('.');
    final stem = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    for (var i = 1; i < 10000; i++) {
      candidate = File('${dir.path}${Platform.pathSeparator}$stem ($i)$ext');
      if (!await candidate.exists()) return candidate;
    }
    return File(
      '${dir.path}${Platform.pathSeparator}${DateTime.now().millisecondsSinceEpoch}_$safe',
    );
  }
}
