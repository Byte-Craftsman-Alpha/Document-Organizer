import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class TransferHistoryEntry {
  const TransferHistoryEntry({
    required this.fileName,
    required this.sizeBytes,
    required this.direction,
    required this.status,
    required this.durationMs,
    required this.peakBps,
    required this.timestampMs,
  });

  final String fileName;
  final int sizeBytes;
  final String direction; // 'sent' | 'received'
  final String status; // 'completed' | 'failed' | 'cancelled' | 'declined'
  final int durationMs;
  final double peakBps;
  final int timestampMs;

  Map<String, dynamic> toJson() => {
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    'direction': direction,
    'status': status,
    'durationMs': durationMs,
    'peakBps': peakBps,
    'timestampMs': timestampMs,
  };

  factory TransferHistoryEntry.fromJson(Map<String, dynamic> m) =>
      TransferHistoryEntry(
        fileName: (m['fileName'] as String?) ?? 'file',
        sizeBytes: (m['sizeBytes'] as int?) ?? 0,
        direction: (m['direction'] as String?) ?? 'received',
        status: (m['status'] as String?) ?? 'completed',
        durationMs: (m['durationMs'] as int?) ?? 0,
        peakBps: (m['peakBps'] as num?)?.toDouble() ?? 0,
        timestampMs: (m['timestampMs'] as int?) ?? 0,
      );
}

/// Persistent Direct Share history with one-tap clear.
class TransferHistory {
  static const _key = 'vaulty.direct_share.history.v1';
  static const _maxEntries = 30;

  static Future<List<TransferHistoryEntry>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return const [];
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((e) => TransferHistoryEntry.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<List<TransferHistoryEntry>> add(
    TransferHistoryEntry entry,
  ) async {
    final current = List<TransferHistoryEntry>.from(await load());
    current.insert(0, entry);
    if (current.length > _maxEntries) {
      current.removeRange(_maxEntries, current.length);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key,
        jsonEncode(current.map((e) => e.toJson()).toList()),
      );
    } catch (_) {}
    return current;
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {}
  }
}
