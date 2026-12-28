import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/domain/listening_stats.dart';
import 'package:pomelo/features/settings/application/listening_stats_service.dart';
import 'package:pomelo/shared/models/track.dart';

void main() {
  test('时长格式化', () {
    expect(formatStatsDuration(0), '0 秒');
    expect(formatStatsDuration(45), '45 秒');
    expect(formatStatsDuration(125), '2 分 5 秒');
    expect(formatStatsDuration(3720), '1 小时 2 分');
  });

  test('统计摘要包含概览与最常听', () {
    final report = ListeningStatsReport(
      daily: const [],
      totalSeconds: 3720,
      totalPlays: 12,
      top: [
        (
          track: const Track(title: '晴天', artists: ['周杰伦']),
          total: const TrackTotal(trackId: 1, plays: 5, playedMs: 900000),
        ),
        (
          track: const Track(title: '无歌手曲', artists: []),
          total: const TrackTotal(trackId: 2, plays: 2, playedMs: 300000),
        ),
      ],
    );
    final text = buildListeningStatsShareText(report, days: 7);
    expect(text, contains('最近 7 天'));
    expect(text, contains('累计时长：1 小时 2 分'));
    expect(text, contains('有效播放：12 次'));
    expect(text, contains('1. 晴天 - 周杰伦（5 次）'));
    expect(text, contains('2. 无歌手曲（2 次）'));
  });

  test('没有最常听时不输出空列表', () {
    final text = buildListeningStatsShareText(
      ListeningStatsReport.empty,
      days: 30,
    );
    expect(text, contains('最近 30 天'));
    expect(text, isNot(contains('最常听')));
  });

  test('最常听最多取 topCount 首', () {
    final report = ListeningStatsReport(
      daily: const [],
      totalSeconds: 60,
      totalPlays: 6,
      top: [
        for (var i = 0; i < 8; i++)
          (
            track: Track(title: '歌$i', artists: const []),
            total: TrackTotal(trackId: i, plays: 1, playedMs: 1000),
          ),
      ],
    );
    final text = buildListeningStatsShareText(report, days: 7);
    expect(text, contains('5. 歌4'));
    expect(text, isNot(contains('6. 歌5')));
  });
}
