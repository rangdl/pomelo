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
      title: '歌$id',
      artists: const ['歌手'],
      trackSources: [TrackSource(id: id, pluginId: 'p1', sourceKey: 'kw')],
    );

    test('累计时长与有效播放次数分别写入', () async {
      final saved = await repo.save(track('abc'));
      final id = saved.track.id!;
      final at = DateTime(2026, 3, 7, 12);
      await repo.recordPlay(
        trackId: id,
        playedAt: at,
        listened: const Duration(seconds: 40),
        validPlay: true,
      );
      await repo.recordPlay(
        trackId: id,
        playedAt: at,
        listened: const Duration(seconds: 10),
      );
      final buckets = await repo.loadListeningStats(
        days: 3650,
        today: DateTime(2026, 3, 7),
      );
      expect(buckets.length, 1);
      expect(buckets.single.playedMs, 50000);
      expect(buckets.single.plays, 1);
    });

    test('updatePlay 累加时长，有效/完成标记只升不降', () async {
      final saved = await repo.save(track('abc'));
      final recordId = await repo.recordPlay(
        trackId: saved.track.id!,
        playedAt: DateTime(2026, 3, 7),
        listened: const Duration(seconds: 5),
      );
      // 短曲 40s：累计到 20s 即达到 50%。
      await repo.updatePlay(
        id: recordId!,
        listened: const Duration(seconds: 10),
        trackDuration: const Duration(seconds: 40),
      );
      await repo.updatePlay(
        id: recordId,
        listened: const Duration(seconds: 6),
        trackDuration: const Duration(seconds: 40),
        completed: true,
      );
      // 再来一小段：不能把已经有效的标记改回 false。
      await repo.updatePlay(
        id: recordId,
        listened: const Duration(seconds: 1),
        trackDuration: const Duration(seconds: 40),
      );
      final row = await (db.select(
        db.playHistory,
      )..where((h) => h.id.equals(recordId))).getSingle();
      expect(row.listenedMs, 22000, reason: '5 + 10 + 6 + 1 秒');
      expect(row.validPlay, isTrue);
      expect(row.completed, isTrue);
    });

    test('按天数范围查询：范围外的记录不参与聚合', () async {
      final saved = await repo.save(track('abc'));
      final id = saved.track.id!;
      final now = DateTime.now();
      await repo.recordPlay(
        trackId: id,
        playedAt: now.subtract(const Duration(days: 20)),
        listened: const Duration(seconds: 10),
      );
      await repo.recordPlay(
        trackId: id,
        playedAt: now,
        listened: const Duration(seconds: 10),
      );
      final recent = await repo.loadListeningStats(days: 7, today: now);
      final wide = await repo.loadListeningStats(days: 30, today: now);
      expect(recent.fold<int>(0, (n, b) => n + b.playedMs), 10000);
      expect(wide.fold<int>(0, (n, b) => n + b.playedMs), 20000);
    });

    test('清空统计', () async {
      final saved = await repo.save(track('abc'));
      await repo.recordPlay(
        trackId: saved.track.id!,
        playedAt: DateTime.now(),
        listened: const Duration(seconds: 10),
      );
      await repo.clearListeningStats();
      expect(await repo.loadListeningStats(), isEmpty);
    });

    test('播放记录随曲目入库后可读回曲目', () async {
      final saved = await repo.save(track('abc'));
      final id = saved.track.id!;
      await repo.recordPlay(
        trackId: id,
        playedAt: DateTime.now(),
        listened: const Duration(seconds: 60),
        validPlay: true,
      );
      final tracks = await repo.loadTracksByIds([id]);
      expect(tracks[id]?.title, '歌abc');
    });
  });
}
