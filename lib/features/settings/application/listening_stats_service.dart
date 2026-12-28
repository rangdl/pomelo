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

/// 时长展示：秒 → 「X 小时 Y 分」/「Y 分 Z 秒」/「Z 秒」。
String formatStatsDuration(int seconds) {
  final h = seconds ~/ 3600;
  final m = (seconds % 3600) ~/ 60;
  final s = seconds % 60;
  if (h > 0) return '$h 小时 $m 分';
  if (m > 0) return '$m 分 $s 秒';
  return '$s 秒';
}

/// 听歌统计的分享摘要文本：概览 + 最常听前几首。
///
/// 纯函数，方便单测；不包含任何个人身份信息。
String buildListeningStatsShareText(
  ListeningStatsReport report, {
  required int days,
  int topCount = 5,
}) {
  final lines = <String>[
    '柚子音乐 · 听歌统计（最近 $days 天）',
    '累计时长：${formatStatsDuration(report.totalSeconds)}',
    '有效播放：${report.totalPlays} 次',
  ];
  final top = report.top.take(topCount).toList();
  if (top.isNotEmpty) {
    lines.add('最常听：');
    for (var i = 0; i < top.length; i++) {
      final item = top[i];
      final rawTitle = item.track.title.trim();
      final title = rawTitle.isEmpty ? '未知' : rawTitle;
      final artist = item.track.artist.trim();
      final name = artist.isEmpty ? title : '$title - $artist';
      lines.add('${i + 1}. $name（${item.total.plays} 次）');
    }
  }
  return lines.join('\n');
}

/// 统计页数据；打开页面时读一次。
final listeningStatsReportProvider = FutureProvider.autoDispose
    .family<ListeningStatsReport, int>((ref, days) async {
      final repo = await ref.watch(trackLibraryRepositoryProvider.future);
      return buildListeningStatsReport(repo, days: days);
    });
