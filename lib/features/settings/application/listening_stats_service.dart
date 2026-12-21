import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../library/data/track_library_repository.dart';
import '../../library/domain/listening_stats.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../../shared/models/track.dart';

/// 统计页展示用的聚合数据。
class ListeningStatsReport {
  const ListeningStatsReport({
    required this.daily,
    required this.totalSeconds,
    required this.totalPlays,
    required this.top,
  });

  /// 最近 7 天（含今天）连续序列。
  final List<DailyTotal> daily;
  final int totalSeconds;
  final int totalPlays;

  /// 最常听曲目（按累计时长降序）。
  final List<({Track track, TrackTotal total})> top;

  static const empty = ListeningStatsReport(
    daily: [],
    totalSeconds: 0,
    totalPlays: 0,
    top: [],
  );
}

/// 构建统计报告：读库、聚合、按 id 补曲目信息。
Future<ListeningStatsReport> buildListeningStatsReport(
  TrackLibraryRepository repo, {
  DateTime? today,
  int days = 7,
}) async {
  final buckets = await repo.loadListeningStats(days: days, today: today);
  final now = today ?? DateTime.now();
  final daily = buildRecentDailySeries(
    buckets: buckets,
    today: now,
    days: days,
  );
  final totals = totalListening(buckets);
  final topTotals = topTracks(buckets: buckets, limit: 10);
  final tracks = await repo.loadTracksByIds(topTotals.map((e) => e.trackId));
  final top = <({Track track, TrackTotal total})>[];
  for (final t in topTotals) {
    final track = tracks[t.trackId];
    if (track != null) top.add((track: track, total: t));
  }
  return ListeningStatsReport(
    daily: daily,
    totalSeconds: totals.seconds,
    totalPlays: totals.plays,
    top: top,
  );
}

/// 统计页数据；打开页面时读一次。
final listeningStatsReportProvider = FutureProvider.autoDispose
    .family<ListeningStatsReport, int>((ref, days) async {
      final repo = await ref.watch(trackLibraryRepositoryProvider.future);
      return buildListeningStatsReport(repo, days: days);
    });
