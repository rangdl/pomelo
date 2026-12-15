import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/application/listening_stats_tracker.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;
  late StreamController<Duration> positions;
  late StreamController<bool> playing;

  Track track(String id, {String title = '歌'}) => Track(
    id: id,
    title: title,
    artists: const ['歌手'],
    trackSources: [TrackSource(id: id, pluginId: 'p1', sourceKey: 'kw')],
  );

  setUp(() {
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
    positions = StreamController<Duration>.broadcast();
    playing = StreamController<bool>.broadcast();
  });

  tearDown(() async {
    await positions.close();
    await playing.close();
    await db.close();
  });

  test('位置推进累计时长，切歌时把上一首写库', () async {
    final t1 = track('1', title: '第一首');
    final t2 = track('2', title: '第二首');
    var current = t1;
    final tracker = ListeningStatsTracker(
      repo: repo,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();

    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    // 切歌：下一条位置属于新曲，应先把上一首结算。
    current = t2;
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final buckets = await repo.loadListeningStats();
    final first = buckets.where((b) => b.trackId == 1).toList();
    expect(first, isNotEmpty, reason: '切歌应把上一首累计写库');
    expect(first.single.playedMs, greaterThanOrEqualTo(2000));
    tracker.dispose();
  });

  test('拖动 seek 的大跳不当作收听时长', () async {
    var current = track('1');
    final tracker = ListeningStatsTracker(
      repo: repo,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    // 一次跳到 120 秒：增量 119s > 10s，不计入。
    positions.add(const Duration(seconds: 120));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 121));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    tracker.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final buckets = await repo.loadListeningStats();
    final total = buckets.fold<int>(0, (n, b) => n + b.playedMs);
    expect(total, lessThan(5000), reason: 'seek 大跳不应算收听时长');
  });

  test('暂停时结算已累计时长', () async {
    var current = track('1');
    final tracker = ListeningStatsTracker(
      repo: repo,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();
    playing.add(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    playing.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final buckets = await repo.loadListeningStats();
    expect(buckets, isNotEmpty);
    expect(buckets.single.playedMs, greaterThanOrEqualTo(2000));
    tracker.dispose();
  });

  test('reportPlaybackCompleted：截断不计有效播放，正常达标记一次', () async {
    final t = track('1');
    await reportPlaybackCompleted(
      repo: repo,
      track: t,
      listened: const Duration(seconds: 200),
      truncated: true,
    );
    expect(await repo.loadListeningStats(), isEmpty);

    await reportPlaybackCompleted(
      repo: repo,
      track: t,
      listened: const Duration(seconds: 60),
      truncated: false,
    );
    final buckets = await repo.loadListeningStats();
    expect(buckets.length, 1);
    expect(buckets.single.plays, 1);
  });
}
