/// 听歌统计的纯逻辑：有效播放判定、日期分桶与聚合。
///
/// 与数据库、播放器解耦，全部可单测。存储形态见 `tables.dart` 的
/// `PlayHistory`：一次播放一行，统计从它聚合。
library;

/// 一次有效播放的最小累计时长。
const Duration kValidPlayMinDuration = Duration(seconds: 30);

/// 一次有效播放要求覆盖曲目的比例（时长未知时只用最小分钟数）。
const double kValidPlayMinRatio = 0.5;

/// 日桶保留天数。
///
/// TODO(retention): 目前**不自动清理** `play_history`，这个常量没有调用方。
/// 真要启用前先解决两个问题：
/// 1. 统计页支持 7/30/90/365 天，35 天会把 90/365 天的数据截断，保留期
///    必须 ≥ 最长统计范围；
/// 2. 清理需要一个触发点（启动时或按天节流），并配 `played_at` 索引。
const int kListeningRetentionDays = 35;

/// 本地日期键 `YYYY-MM-DD`。
String dayKeyOf(DateTime time) {
  final y = time.year.toString().padLeft(4, '0');
  final m = time.month.toString().padLeft(2, '0');
  final d = time.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// 是否算一次有效播放。
///
/// 规则：累计 ≥ 30 秒，或 ≥ 曲目时长 50%（两者取较小值）；试听/截断
/// 不调用本判定（调用方直接不计 `plays`）。
bool isValidPlay({required Duration listened, Duration? trackDuration}) {
  if (listened <= Duration.zero) return false;
  if (listened >= kValidPlayMinDuration) return true;
  if (trackDuration != null && trackDuration > Duration.zero) {
    final half = Duration(
      microseconds: (trackDuration.inMicroseconds * kValidPlayMinRatio).round(),
    );
    return listened >= half;
  }
  return false;
}

/// 某天某曲的统计桶。
class ListeningDayBucket {
  const ListeningDayBucket({
    required this.day,
    this.trackId = 0,
    this.plays = 0,
    this.playedMs = 0,
    this.lastPlayedAt,
  });

  final String day;
  final int trackId;
  final int plays;
  final int playedMs;
  final int? lastPlayedAt;

  ListeningDayBucket copyWith({int? plays, int? playedMs, int? lastPlayedAt}) {
    return ListeningDayBucket(
      day: day,
      trackId: trackId,
      plays: plays ?? this.plays,
      playedMs: playedMs ?? this.playedMs,
      lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
    );
  }
}

/// 按天聚合后的总时长 / 次数（跨曲目）。
class DailyTotal {
  const DailyTotal({
    required this.day,
    required this.seconds,
    required this.plays,
  });

  final String day;
  final int seconds;
  final int plays;
}

/// 把「按天 + 曲目」的桶汇总成按天总量，只保留最近 [days] 天（含 [today]）。
///
/// 返回按日期升序的连续序列（缺失日期补 0），供 7 天柱状图直接消费。
List<DailyTotal> buildRecentDailySeries({
  required List<ListeningDayBucket> buckets,
  required DateTime today,
  int days = 7,
}) {
  final byDay = <String, int>{};
  final playsByDay = <String, int>{};
  for (final b in buckets) {
    byDay[b.day] = (byDay[b.day] ?? 0) + b.playedMs;
    playsByDay[b.day] = (playsByDay[b.day] ?? 0) + b.plays;
  }
  final out = <DailyTotal>[];
  final base = DateTime(today.year, today.month, today.day);
  for (var i = days - 1; i >= 0; i--) {
    final d = base.subtract(Duration(days: i));
    final key = dayKeyOf(d);
    out.add(
      DailyTotal(
        day: key,
        seconds: ((byDay[key] ?? 0) / 1000).round(),
        plays: playsByDay[key] ?? 0,
      ),
    );
  }
  return out;
}

/// 曲目聚合（Top 曲目用）。
class TrackTotal {
  const TrackTotal({
    required this.trackId,
    required this.plays,
    required this.playedMs,
    this.lastPlayedAt,
  });

  final int trackId;
  final int plays;
  final int playedMs;
  final int? lastPlayedAt;
}

/// 把按天桶按曲目汇总，按累计时长降序取前 [limit] 首。
List<TrackTotal> topTracks({
  required List<ListeningDayBucket> buckets,
  int limit = 10,
}) {
  final byTrack = <int, TrackTotal>{};
  for (final b in buckets) {
    if (b.trackId <= 0) continue;
    final prev = byTrack[b.trackId];
    final lastAt = prev?.lastPlayedAt ?? b.lastPlayedAt;
    byTrack[b.trackId] = TrackTotal(
      trackId: b.trackId,
      plays: (prev?.plays ?? 0) + b.plays,
      playedMs: (prev?.playedMs ?? 0) + b.playedMs,
      lastPlayedAt: (prev?.lastPlayedAt != null && b.lastPlayedAt != null)
          ? (prev!.lastPlayedAt! > b.lastPlayedAt!
                ? prev.lastPlayedAt
                : b.lastPlayedAt)
          : (b.lastPlayedAt ?? lastAt),
    );
  }
  final list = byTrack.values.toList()
    ..sort((a, b) {
      final byMs = b.playedMs.compareTo(a.playedMs);
      if (byMs != 0) return byMs;
      return b.plays.compareTo(a.plays);
    });
  return list.take(limit).toList();
}

/// 应保留的最早日期（含）。
String retentionCutoffDay(
  DateTime today, {
  int days = kListeningRetentionDays,
}) {
  final base = DateTime(today.year, today.month, today.day);
  return dayKeyOf(base.subtract(Duration(days: days - 1)));
}

/// 累计总时长（秒）与总次数。
({int seconds, int plays}) totalListening(List<ListeningDayBucket> buckets) {
  var ms = 0;
  var plays = 0;
  for (final b in buckets) {
    ms += b.playedMs;
    plays += b.plays;
  }
  return (seconds: (ms / 1000).round(), plays: plays);
}
