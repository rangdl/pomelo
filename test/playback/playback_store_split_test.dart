import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 播放快照拆表（`playback_queue_items` + `playback_cursors`）的回归。
///
/// 拆表的动机：位置每秒变一次，而旧结构把整个队列序列化成一份 JSON，
/// 每次位置变化都要重写几 MB 字符串。拆开后位置更新只写一行整数。
///
/// 拆表的风险全在**兼容性**上，所以这里重点盯：
/// 1. 已入库曲目只存 `track_id`，未入库曲目存 `track_json`；
/// 2. 备份包 JSON 形状不变，旧备份能恢复、新备份旧版本也能读；
/// 3. 单条曲目损坏不会让整份恢复失败。
void main() {
  late LibraryDatabase db;

  setUp(() => db = LibraryDatabase.memory());
  tearDown(() => db.close());

  Track track(String id, {String title = ''}) => Track(
    title: title.isEmpty ? '曲目$id' : title,
    artists: const ['歌手'],
    trackSources: [TrackSource(id: id, pluginId: 'pm.demo', sourceKey: 'kg')],
  );

  group('读写往返', () {
    test('保存整份快照后能原样读回', () async {
      final snapshot = PlaybackSnapshot(
        queue: [track('a'), track('b'), track('c')],
        index: 1,
        mode: PlayMode.singleLoop,
        position: const Duration(seconds: 42),
        duration: const Duration(minutes: 3),
      );
      await savePlaybackSnapshot(snapshot, database: db);

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.map((t) => t.primarySource!.id), ['a', 'b', 'c']);
      expect(restored.index, 1);
      expect(restored.mode, PlayMode.singleLoop);
      expect(restored.position, const Duration(seconds: 42));
      expect(restored.duration, const Duration(minutes: 3));
    });

    test('已入库曲目只写 track_id，未入库写 track_json', () async {
      var saved = await db
          .into(db.tracks)
          .insert(
            TracksCompanion.insert(
              uid: 'uid-a',
              title: '已入库',
              createdAt: 0,
              updatedAt: 0,
            ),
          );
      final inLibrary = Track(
        id: saved,
        title: '已入库',
        artists: const ['歌手'],
        trackSources: const [
          TrackSource(id: 'a', pluginId: 'pm.demo', sourceKey: 'kg'),
        ],
      );
      await savePlaybackSnapshot(
        PlaybackSnapshot(
          queue: [inLibrary, track('b')],
          index: 0,
          mode: PlayMode.listLoop,
        ),
        database: db,
      );
      final rows = await (db.select(
        db.playbackQueueItems,
      )..orderBy([(r) => OrderingTerm.asc(r.position)])).get();
      expect(rows[0].trackId, saved);
      expect(rows[0].trackJson, isNull);
      expect(rows[1].trackId, isNull);
      expect(rows[1].trackJson, isNotNull);

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.map((t) => t.title), ['已入库', '曲目b']);
    });

    test('队列顺序按 position 保持，不依赖插入顺序', () async {
      await savePlaybackQueue([
        track('a'),
        track('b'),
        track('c'),
      ], database: db);
      await savePlaybackCursor(
        queueIndex: 2,
        position: Duration.zero,
        mode: PlayMode.listLoop,
        database: db,
      );
      // 打乱物理顺序：读取必须按 position 排。
      await db.customStatement(
        'UPDATE playback_queue_items SET position = 100 WHERE position = 0',
      );

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.queue.map((t) => t.primarySource!.id), ['b', 'c', 'a']);
    });

    test('只写游标时队列不受影响（拆表的核心场景）', () async {
      await savePlaybackSnapshot(
        PlaybackSnapshot(
          queue: [track('a'), track('b')],
          index: 0,
          mode: PlayMode.listLoop,
          position: Duration.zero,
        ),
        database: db,
      );
      await savePlaybackCursor(
        queueIndex: 1,
        position: const Duration(seconds: 90),
        duration: const Duration(minutes: 4),
        mode: PlayMode.sequential,
        database: db,
      );

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.queue.map((t) => t.primarySource!.id), ['a', 'b']);
      expect(restored.index, 1);
      expect(restored.position, const Duration(seconds: 90));
      expect(restored.mode, PlayMode.sequential);
    });

    test('没有游标时返回 null（不会拿旧行的队列当有效数据）', () async {
      await savePlaybackQueue([track('a')], database: db);
      expect(await loadPlaybackSnapshot(database: db), isNull);
    });

    test('清空后读回 null', () async {
      await savePlaybackSnapshot(
        PlaybackSnapshot(
          queue: [track('a')],
          index: 0,
          mode: PlayMode.listLoop,
        ),
        database: db,
      );
      await clearPlaybackSnapshot(database: db);
      expect(await loadPlaybackSnapshot(database: db), isNull);
    });
  });

  group('损坏数据', () {
    test('单条曲目 JSON 损坏时跳过，其余仍能恢复', () async {
      await savePlaybackQueue([
        track('a'),
        track('b'),
        track('c'),
      ], database: db);
      await savePlaybackCursor(
        queueIndex: 0,
        position: Duration.zero,
        mode: PlayMode.listLoop,
        database: db,
      );
      await (db.update(db.playbackQueueItems)
            ..where((r) => r.position.equals(1)))
          .write(const PlaybackQueueItemsCompanion(trackJson: Value('{坏数据')));

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.map((t) => t.primarySource!.id), ['a', 'c']);
    });

    test('索引越界时夹到合法范围', () async {
      await savePlaybackQueue([track('a'), track('b')], database: db);
      await savePlaybackCursor(
        queueIndex: 99,
        position: Duration.zero,
        mode: PlayMode.listLoop,
        database: db,
      );
      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.index, 1);
    });

    test('未知模式名回落到列表循环', () async {
      await savePlaybackQueue([track('a')], database: db);
      await savePlaybackCursor(
        queueIndex: 0,
        position: Duration.zero,
        mode: PlayMode.listLoop,
        database: db,
      );
      await (db.update(db.playbackCursors))
          .write(const PlaybackCursorsCompanion(mode: Value('noSuchMode')));
      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.mode, PlayMode.listLoop);
    });
  });

  group('备份格式不变', () {
    test('导出的 JSON 与旧版 PlaybackSnapshot.toJson() 完全一致', () async {
      final snapshot = PlaybackSnapshot(
        queue: [track('a'), track('b')],
        index: 1,
        mode: PlayMode.singleLoop,
        position: const Duration(seconds: 12),
        duration: const Duration(minutes: 3),
      );
      await savePlaybackSnapshot(snapshot, database: db);

      final sections = LibraryBackupSections(db);
      final exported = await sections.exportPlayback();
      expect(exported, isNotNull);
      // 与内存模型直接序列化的结果相同：备份形状不因拆表而改变。
      expect(exported, snapshot.toJson());
    });

    test('导入后再导出结果一致（往返）', () async {
      final payload = PlaybackSnapshot(
        queue: [track('x'), track('y'), track('z')],
        index: 2,
        mode: PlayMode.sequential,
        position: const Duration(seconds: 33),
        duration: const Duration(minutes: 5),
      ).toJson();

      final sections = LibraryBackupSections(db);
      await sections.importPlayback(payload);
      final roundTrip = await sections.exportPlayback();
      expect(roundTrip, payload);
    });

    test('损坏的备份 payload 不写入任何数据', () async {
      final sections = LibraryBackupSections(db);
      await sections.importPlayback({'queue': 'not a list'});
      expect(await loadPlaybackSnapshot(database: db), isNull);
    });
  });
}

/// 已入库曲目在队列里按 `track_id` 解析，需要能读回正常 Track。
// ignore: unused_element
Future<Track?> _loadById(LibraryDatabase db, int id) =>
    TrackLibraryRepository(db).loadTrack(id);
