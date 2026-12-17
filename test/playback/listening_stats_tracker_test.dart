import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/application/listening_stats_tracker.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 可制造真实重叠的仓库桩：卡住 recordPlay，观察并发写与迟到回写。
class _GatedRepo extends TrackLibraryRepository {
  _GatedRepo(super.db);

  Completer<void>? _pendingGate;
  Completer<void>? _activeGate;
  int recordPlayCalls = 0;
  final List<int> updateIds = [];

  void blockNextRecordPlay() {
    _pendingGate = Completer<void>();
  }

  void releaseRecordPlay() {
    final gate = _activeGate ?? _pendingGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    _activeGate = null;
    _pendingGate = null;
  }

  @override
  Future<int?> recordPlay({
    required int trackId,
    required DateTime playedAt,
    required Duration listened,
    bool validPlay = false,
    bool completed = false,
  }) async {
    recordPlayCalls++;
    final gate = _pendingGate;
    _pendingGate = null;
    if (gate != null) {
      _activeGate = gate;
      await gate.future;
      _activeGate = null;
    }
    return super.recordPlay(
      trackId: trackId,
      playedAt: playedAt,
      listened: listened,
      validPlay: validPlay,
      completed: completed,
    );
  }

  @override
  Future<void> updatePlay({
    required int id,
    required Duration listened,
    Duration? trackDuration,
    bool completed = false,
  }) async {
    updateIds.add(id);
    return super.updatePlay(
      id: id,
      listened: listened,
      trackDuration: trackDuration,
      completed: completed,
    );
  }
}

void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;
  late StreamController<Duration> positions;
  late StreamController<bool> playing;

  Track track(String id, {String title = '歌'}) => Track(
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

  Future<Track> saved(String id, {String title = '歌'}) async =>
      (await repo.save(track(id, title: title))).track;

  test('位置推进累计时长，切歌时把上一首写库', () async {
    final t1 = await saved('1', title: '第一首');
    final t2 = await saved('2', title: '第二首');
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
    current = t2;
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final buckets = await repo.loadListeningStats();
    final first = buckets.where((b) => b.trackId == t1.id).toList();
    expect(first, isNotEmpty, reason: '切歌应把上一首累计写库');
    expect(first.single.playedMs, greaterThanOrEqualTo(2000));
    tracker.dispose();
  });

  test('拖动 seek 的大跳不当作收听时长', () async {
    final t = await saved('1');
    var current = t;
    final tracker = ListeningStatsTracker(
      repo: repo,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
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
    final t = await saved('1');
    var current = t;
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

  test('切歌时上一首的写入迟到完成，不污染新会话的记录归属', () async {
    final gated = _GatedRepo(db);
    final t1 = (await gated.save(track('1', title: '第一首'))).track;
    final t2 = (await gated.save(track('2', title: '第二首'))).track;
    var current = t1;
    final tracker = ListeningStatsTracker(
      repo: gated,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();

    gated.blockNextRecordPlay();
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    current = t2;
    positions.add(const Duration(seconds: 1)); // 切歌：flush 第一首，卡在 gate
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(gated.recordPlayCalls, 1);

    positions.add(const Duration(seconds: 3)); // 第二首先落库
    await Future<void>.delayed(const Duration(milliseconds: 10));
    playing.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(gated.recordPlayCalls, 2);

    // 放行第一首迟到的写入。
    gated.releaseRecordPlay();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // 第二首继续播放并再次结算：必须更新到第二首自己的记录上。
    playing.add(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    playing.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final buckets = await gated.loadListeningStats();
    final first = buckets.where((b) => b.trackId == t1.id).toList();
    final second = buckets.where((b) => b.trackId == t2.id).toList();
    expect(first.single.playedMs, 2000, reason: '第一首只应记自己的 2s');
    expect(second.single.playedMs, 4000, reason: '第二首后续增量不能记到第一首头上');
    tracker.dispose();
  });

  test('同一会话的写库重叠时串行执行，不重复建记录行', () async {
    final gated = _GatedRepo(db);
    final t = (await gated.save(track('1'))).track;
    var current = t;
    final tracker = ListeningStatsTracker(
      repo: gated,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();

    gated.blockNextRecordPlay();
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    playing.add(false); // 第一次 flush，卡在 recordPlay
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(gated.recordPlayCalls, 1);

    playing.add(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    playing.add(false); // 第二次 flush 应排在第一次后面
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(gated.recordPlayCalls, 1, reason: '同会话写入必须串行');

    gated.releaseRecordPlay();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(gated.recordPlayCalls, 1);
    expect(gated.updateIds, hasLength(1));

    final buckets = await gated.loadListeningStats();
    expect(buckets.single.playedMs, 4000);
    tracker.dispose();
  });

  test('未入库曲目（Track.id 为空）不写播放记录', () async {
    var current = track('unsaved');
    final tracker = ListeningStatsTracker(
      repo: repo,
      positionStream: positions.stream,
      playingStream: playing.stream,
      currentTrack: () => current,
    );
    tracker.start();
    positions.add(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    positions.add(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    tracker.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await repo.loadListeningStats(), isEmpty);
  });
}
