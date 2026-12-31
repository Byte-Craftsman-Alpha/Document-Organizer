import 'dart:collection';
import '../domain/transfer_models.dart';

class InFlightChunk {
  InFlightChunk({
    required this.index,
    required this.sizeBytes,
    required this.linkId,
    required this.startedAt,
    this.hedgeCount = 0,
  });

  final int index;
  final int sizeBytes;
  final int linkId;
  final DateTime startedAt;
  final int hedgeCount;
}

class ScheduledDispatch {
  const ScheduledDispatch({
    required this.chunkIndex,
    required this.linkId,
    required this.isHedge,
  });

  final int chunkIndex;
  final int linkId;
  final bool isHedge;
}

/// Dynamic multi-path chunk scheduler featuring:
/// - EWMA throughput & RTT tracking per link
/// - ETA-weighted assignment across all healthy links
/// - Straggler racing (hedging) onto faster links when ETA math proves a win
/// - Exponential error penalty backoff with automatic recovery on success
/// - Bounded in-flight memory budget for 2-3 GB RAM devices
class DynamicScheduler {
  DynamicScheduler({
    required this.totalChunks,
    required int Function(int index) chunkLength,
    this.maxInFlightBytes = 8 * 1024 * 1024,
    this.maxHedgesPerChunk = 1,
    this.hedgeRatio = 0.7,
    List<int>? initialMissing,
  }) : _chunkLength = chunkLength,
       _pending = Queue<int>.from(
         initialMissing ?? List<int>.generate(totalChunks, (i) => i),
       );

  final int totalChunks;
  final int Function(int index) _chunkLength;
  final int maxInFlightBytes;
  final int maxHedgesPerChunk;
  final double hedgeRatio;

  final Queue<int> _pending;
  final _completed = <int>{};
  final _inFlightByChunk = <int, List<InFlightChunk>>{};
  final _hedgeCounts = <int, int>{};
  final _links = <int, LinkMetrics>{};
  DateTime _lastAnyAck = DateTime.now();

  int hedgedCount = 0;
  int retriedCount = 0;

  bool get isComplete => _completed.length >= totalChunks;
  int get completedCount => _completed.length;
  int get pendingCount => _pending.length;

  List<LinkMetrics> get metrics => _links.values.toList(growable: false);

  int get totalInFlightBytes =>
      _links.values.fold<int>(0, (sum, l) => sum + l.inFlightBytes);

  double get aggregateSpeedBps => _links.values
      .where((l) => l.state == LinkState.active)
      .fold<double>(0, (sum, l) => sum + l.speedBps);

  void registerLink(LinkMetrics link) {
    _links[link.linkId] = link;
  }

  void updateLinkState(int linkId, LinkState state) {
    final current = _links[linkId];
    if (current == null) return;
    _links[linkId] = current.copyWith(state: state);
    if (state == LinkState.closed || state == LinkState.degraded) {
      // Immediately re-queue any chunk whose only active flight was on this link.
      final affected = <int>[];
      for (final entry in _inFlightByChunk.entries) {
        entry.value.removeWhere((f) => f.linkId == linkId);
        if (entry.value.isEmpty && !_completed.contains(entry.key)) {
          affected.add(entry.key);
        }
      }
      var released = 0;
      for (final idx in affected) {
        _inFlightByChunk.remove(idx);
        released += _chunkLength(idx);
        _pending.addFirst(idx);
        retriedCount++;
      }
      _links[linkId] = _links[linkId]!.copyWith(
        inFlightBytes: (current.inFlightBytes - released).clamp(0, 1 << 30),
      );
    }
  }

  void recordPingRtt(int linkId, double rttMs) {
    final current = _links[linkId];
    if (current == null) return;
    final nextRtt = 0.7 * current.rttMs + 0.3 * rttMs.clamp(1, 30000);
    _links[linkId] = current.copyWith(rttMs: nextRtt);
  }

  /// Picks the next best (chunk, link) dispatches, including straggler hedges.
  List<ScheduledDispatch> pollDispatches({DateTime? now}) {
    final clock = now ?? DateTime.now();
    final activeLinks = _links.values
        .where((l) => l.state == LinkState.active)
        .toList();
    if (activeLinks.isEmpty) return const [];

    final out = <ScheduledDispatch>[];

    // 1. Primary chunk assignments while under bounded memory budget.
    while (_pending.isNotEmpty && totalInFlightBytes < maxInFlightBytes) {
      final chunkIndex = _pending.first;
      final size = _chunkLength(chunkIndex);
      if (totalInFlightBytes + size > maxInFlightBytes &&
          totalInFlightBytes > 0) {
        break;
      }
      final best = _bestLink(activeLinks, size);
      if (best == null) break;
      _pending.removeFirst();
      _assign(chunkIndex, size, best.linkId, clock, isHedge: false);
      out.add(
        ScheduledDispatch(
          chunkIndex: chunkIndex,
          linkId: best.linkId,
          isHedge: false,
        ),
      );
    }

    // 2. Timeout recovery & straggler racing (hedging).
    // IMPORTANT: Never block timeout/hedge recovery when totalInFlightBytes == maxInFlightBytes!
    // Otherwise a single dropped/slow chunk permanently deadlocks the transfer.
    if (activeLinks.isNotEmpty) {
      final stalledToRequeue = <(int, int)>[];
      for (final entry in _inFlightByChunk.entries) {
        final chunkIndex = entry.key;
        if (_completed.contains(chunkIndex)) continue;
        final flights = entry.value;
        if (flights.isEmpty) continue;
        final size = _chunkLength(chunkIndex);

        // Wi-Fi anti-bufferbloat: only rescue a stalled chunk when NO ACK has
        // arrived on ANY link for >6s (or an alternate faster link exists and
        // this chunk has been silent >6s), preventing duplicate storms on 2.4 GHz!
        final globalIdleMs = clock.difference(_lastAnyAck).inMilliseconds;
        final oldest = flights
            .map((f) => clock.difference(f.startedAt).inMilliseconds)
            .reduce((a, b) => a > b ? a : b);
        if (oldest > 6000 && globalIdleMs > 3000) {
          final usedLinks = flights.map((f) => f.linkId).toSet();
          LinkMetrics? rescue;
          for (final candidate in activeLinks) {
            if (!usedLinks.contains(candidate.linkId)) {
              rescue = candidate;
              break;
            }
          }
          rescue ??= activeLinks.first;
          if ((_hedgeCounts[chunkIndex] ?? 0) < maxHedgesPerChunk) {
            _hedgeCounts[chunkIndex] = (_hedgeCounts[chunkIndex] ?? 0) + 1;
            hedgedCount++;
            stalledToRequeue.add((chunkIndex, rescue.linkId));
            out.add(
              ScheduledDispatch(
                chunkIndex: chunkIndex,
                linkId: rescue.linkId,
                isHedge: true,
              ),
            );
          }
          continue;
        }

        // Fast hedging when multiple links are active and memory budget has room.
        if (activeLinks.length > 1 && totalInFlightBytes < maxInFlightBytes) {
          final hedges = _hedgeCounts[chunkIndex] ?? 0;
          if (hedges >= maxHedgesPerChunk) continue;
          final usedLinks = flights.map((f) => f.linkId).toSet();

          var bestCurrentRemaining = double.infinity;
          for (final f in flights) {
            final m = _links[f.linkId];
            if (m == null || m.state != LinkState.active) continue;
            final elapsed =
                clock.difference(f.startedAt).inMilliseconds / 1000.0;
            final estTotal = (f.sizeBytes / m.speedBps.clamp(1024, 1e10)) +
                (m.rttMs / 1000.0);
            final rem = (estTotal - elapsed).clamp(0.0, 60.0);
            if (rem < bestCurrentRemaining) bestCurrentRemaining = rem;
          }

          LinkMetrics? racer;
          var racerEta = double.infinity;
          for (final candidate in activeLinks) {
            if (usedLinks.contains(candidate.linkId)) continue;
            final eta = candidate.estimateEtaSeconds(size);
            if (eta < hedgeRatio * bestCurrentRemaining && eta < racerEta) {
              racerEta = eta;
              racer = candidate;
            }
          }
          if (racer != null) {
            _hedgeCounts[chunkIndex] = hedges + 1;
            hedgedCount++;
            _assign(chunkIndex, size, racer.linkId, clock, isHedge: true);
            out.add(
              ScheduledDispatch(
                chunkIndex: chunkIndex,
                linkId: racer.linkId,
                isHedge: true,
              ),
            );
          }
        }
      }
      for (final (ci, lid) in stalledToRequeue) {
        final size = _chunkLength(ci);
        _assign(ci, size, lid, clock, isHedge: true);
      }
    }

    return out;
  }

  void _assign(
    int chunkIndex,
    int size,
    int linkId,
    DateTime now, {
    required bool isHedge,
  }) {
    final flight = InFlightChunk(
      index: chunkIndex,
      sizeBytes: size,
      linkId: linkId,
      startedAt: now,
      hedgeCount: isHedge ? (_hedgeCounts[chunkIndex] ?? 1) : 0,
    );
    (_inFlightByChunk[chunkIndex] ??= []).add(flight);
    final m = _links[linkId]!;
    _links[linkId] = m.copyWith(inFlightBytes: m.inFlightBytes + size);
  }

  LinkMetrics? _bestLink(List<LinkMetrics> active, int extraBytes) {
    LinkMetrics? best;
    var bestEta = double.infinity;
    for (final l in active) {
      // Spread initial load across all parallel streams instead of dumping 8 chunks on L1.
      final eta = l.estimateEtaSeconds(extraBytes) +
          (l.inFlightBytes / (1024 * 1024)) * 0.05;
      if (eta < bestEta) {
        bestEta = eta;
        best = l;
      }
    }
    return best;
  }

  /// Marks a chunk completed (idempotent — safe for racing duplicates).
  void markAcked(int chunkIndex, int linkId, {DateTime? now}) {
    final clock = now ?? DateTime.now();
    _lastAnyAck = clock;
    final flights = _inFlightByChunk.remove(chunkIndex);
    if (flights != null) {
      for (final f in flights) {
        final m = _links[f.linkId];
        if (m == null) continue;
        final nextInFlight =
            (m.inFlightBytes - f.sizeBytes).clamp(0, 1 << 30);
        if (f.linkId == linkId) {
          final elapsedSec =
              (clock.difference(f.startedAt).inMicroseconds / 1e6)
                  .clamp(0.001, 60.0);
          final sampleSpeed = f.sizeBytes / elapsedSec;
          _links[f.linkId] = m.copyWith(
            inFlightBytes: nextInFlight,
            bytesTransferred: m.bytesTransferred + f.sizeBytes,
            speedBps: 0.7 * m.speedBps + 0.3 * sampleSpeed,
            penalty: (m.penalty * 0.8).clamp(1.0, 16.0),
          );
        } else {
          _links[f.linkId] = m.copyWith(inFlightBytes: nextInFlight);
        }
      }
    }
    _completed.add(chunkIndex);
  }

  /// Marks a chunk failed/corrupt on [linkId], applies backoff penalty, and re-queues.
  void markFailed(int chunkIndex, int linkId) {
    final flights = _inFlightByChunk[chunkIndex];
    if (flights != null) {
      flights.removeWhere((f) => f.linkId == linkId);
      if (flights.isEmpty) _inFlightByChunk.remove(chunkIndex);
    }
    final m = _links[linkId];
    if (m != null) {
      final size = _chunkLength(chunkIndex);
      _links[linkId] = m.copyWith(
        inFlightBytes: (m.inFlightBytes - size).clamp(0, 1 << 30),
        errorCount: m.errorCount + 1,
        penalty: (m.penalty * 2.0).clamp(1.0, 16.0),
      );
    }
    if (!_completed.contains(chunkIndex) &&
        !(_inFlightByChunk.containsKey(chunkIndex))) {
      _pending.addFirst(chunkIndex);
      retriedCount++;
    }
  }
}
