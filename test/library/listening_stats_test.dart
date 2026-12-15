import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/listening_stats.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

void main() {
  group('有效播放判定', () {
    test('累计 30 秒即有效', () {
      expect(isValidPlay(listened: const Duration(seconds: 30)), isTrue);
      expect(isValidPlay(listened: const Duration(seconds: 29)), isFalse);
    });

    test('短曲按 50% 判定（取较小值）', () {
      expect(
        isValidPlay(
          listened: const Duration(seconds: 10),
          trackDuration: const Duration(seconds: 20),
        ),
        isTrue,
      );
      expect(
        isValidPlay(
          listened: const Duration(seconds: 9),
          trackDuration: const Duration(seconds: 20),
        ),
        isFalse,
      );
    });

    test('零或负数时长无效', () {
      expect(isValidPlay(listened: Duration.zero), isFalse);
      expect(isValidPlay(listened: const Duration(seconds: -1)), isFalse);
    });
  });

  group('日期分桶与 7 天序列', () {
    test('dayKeyOf 使用本地日期', () {
      expect(dayKeyOf(DateTime(2026, 3, 5, 23, 59)), '2026-03-05');
    });

    test('最近 7 天连续补齐缺失日期', () {
      final today = DateTime(2026, 3, 7);
      final buckets = [
        const ListeningDayBucket(day: '2026-03-07', playedMs: 120000, plays: 2),
        const ListeningDayBucket(day: '2026-03-05', playedMs: 60000, plays: 1),
      ];
      final series = buildRecentDailySeries(buckets: buckets, today: today);
      expect(series.length, 7);
      expect(series.first.day, '2026-03-01');
      expect(series.last.day, '2026-03-07');
      expect(series.last.seconds, 120);
      expect(series[4].seconds, 60);
      expect(series[0].seconds, 0);
    });

    test('35 天裁剪边界', () {
      final today = DateTime(2026, 3, 31);
      final cutoff = retentionCutoffDay(today);
      // 3 月 31 日往前 34 天 = 2 月 25 日。
      expect(cutoff, '2026-02-25');
    });
  });

  group('曲目聚合', () {
    test('按累计时长降序取前 N 首', () {
      final buckets = [
        const ListeningDayBucket(
          day: '2026-03-01',
          trackId: 1,
          playedMs: 1000,
          plays: 1,
        ),
        const ListeningDayBucket(
          day: '2026-03-02',
          trackId: 1,
          playedMs: 2000,
          plays: 1,
        ),
        const ListeningDayBucket(
          day: '2026-03-01',
          trackId: 2,
          playedMs: 5000,
          plays: 3,
        ),
      ];
      final top = topTracks(buckets: buckets, limit: 1);
      expect(top.length, 1);
      expect(top.single.trackId, 2);
      expect(top.single.playedMs, 5000);
    });
  });

  group('仓库读写与裁剪', () {
    late LibraryDatabase db;
    late TrackLibraryRepository repo;

    setUp(() {
      db = LibraryDatabase.memory();
      repo = TrackLibraryRepository(db);
    });

    tearDown(() => db.close());

    Track track(String id) => Track(
      id: id,
      title: '歌$id',
      artists: const ['歌手'],
      trackSources: [TrackSource(id: id, pluginId: 'p1', sourceKey: 'kw')],
    );

    test('累计时长与有效播放次数分别写入', () async {
      final at = DateTime(2026, 3, 7, 12);
      await repo.recordListening(
        at: at,
        listened: const Duration(seconds: 40),
        trackId: 1,
        validPlay: true,
      );
      await repo.recordListening(
        at: at,
        listened: const Duration(seconds: 10),
        trackId: 1,
      );
      final buckets = await repo.loadListeningStats();
      expect(buckets.length, 1);
      expect(buckets.single.playedMs, 50000);
      expect(buckets.single.plays, 1);
    });

    test('超过 35 天的日桶会被裁剪', () async {
      final old = DateTime.now().subtract(const Duration(days: 40));
      await repo.recordListening(
        at: old,
        listened: const Duration(seconds: 10),
        trackId: 1,
      );
      await repo.recordListening(
        at: DateTime.now(),
        listened: const Duration(seconds: 10),
        trackId: 1,
      );
      final buckets = await repo.loadListeningStats();
      expect(buckets.length, 1);
      expect(buckets.single.day, dayKeyOf(DateTime.now()));
    });

    test('清空统计', () async {
      await repo.recordListening(
        at: DateTime.now(),
        listened: const Duration(seconds: 10),
        trackId: 1,
      );
      await repo.clearListeningStats();
      expect(await repo.loadListeningStats(), isEmpty);
    });

    test('统计表随曲目入库后可读回曲目', () async {
      final saved = await repo.save(track('abc'));
      final id = int.parse(saved.track.id);
      await repo.recordListening(
        at: DateTime.now(),
        listened: const Duration(seconds: 60),
        trackId: id,
        validPlay: true,
      );
      final tracks = await repo.loadTracksByIds([id]);
      expect(tracks[id]?.title, '歌abc');
    });
  });
}
