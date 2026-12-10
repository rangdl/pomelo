import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 播放快照拆表（`playback_queue` + `playback_cursors`）的回归。
///
/// 拆表的动机：位置每秒变一次，而旧结构把整个队列序列化成一份 JSON，
/// 每次位置变化都要重写几 MB 字符串。拆开后位置更新只写一行整数。
///
/// 拆表的风险全在**兼容性**上，所以这里重点盯：
/// 1. v2 旧行（`snapshots`）能被懒迁移接住；
/// 2. 备份包 JSON 形状不变，旧备份能恢复、新备份旧版本也能读；
/// 3. 单条曲目损坏不会让整份恢复失败。
void main() {
  late LibraryDatabase db;

  setUp(() => db = LibraryDatabase.memory());
  tearDown(() => db.close());

  Track track(String id, {String title = ''}) => Track(
    id: id,
    title: title.isEmpty ? '曲目$id' : title,
    artists: const ['歌手'],
    trackSources: [TrackSource(id: id, pluginId: 'pm.demo', sourceKey: 'kg')],
  );

  /// 按 v2 的老办法写一行 `snapshots`（整份 JSON）。
  Future<void> writeLegacyRow(PlaybackSnapshot snapshot) async {
    await db
        .into(db.snapshots)
        .insertOnConflictUpdate(
          SnapshotsCompanion.insert(
            kind: 'playback',
            payload: jsonEncode(snapshot.toJson()),
          ),
        );
  }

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
      expect(restored!.queue.map((t) => t.id), ['a', 'b', 'c']);
      expect(restored.index, 1);
      expect(restored.mode, PlayMode.singleLoop);
      expect(restored.position, const Duration(seconds: 42));
      expect(restored.duration, const Duration(minutes: 3));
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
      // 打乱行的物理顺序：读取必须按 position 排。
      await (db.update(db.playbackQueue)..where((r) => r.position.equals(0)))
          .write(const PlaybackQueueCompanion(position: Value(9)));

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.queue.map((t) => t.id), ['b', 'c', 'a']);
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
      expect(restored!.queue.map((t) => t.id), ['a', 'b']);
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

  group('旧格式兼容', () {
    test('只有 v2 旧行时能读出来（懒迁移）', () async {
      await writeLegacyRow(
        PlaybackSnapshot(
          queue: [track('old1'), track('old2')],
          index: 1,
          mode: PlayMode.listLoop,
          position: const Duration(seconds: 7),
          duration: const Duration(minutes: 2),
        ),
      );

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.map((t) => t.id), ['old1', 'old2']);
      expect(restored.position, const Duration(seconds: 7));
    });

    test('懒迁移后新表真的有数据，第二次读不再依赖旧行', () async {
      await writeLegacyRow(
        PlaybackSnapshot(
          queue: [track('a')],
          index: 0,
          mode: PlayMode.listLoop,
          position: const Duration(seconds: 3),
        ),
      );
      await loadPlaybackSnapshot(database: db);

      // 删掉旧行，新表必须仍然完整。
      await db.delete(db.snapshots).go();
      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.single.id, 'a');
      expect(restored.position, const Duration(seconds: 3));
    });

    test('旧行保留不删（回退旧版本仍能读到）', () async {
      await writeLegacyRow(
        PlaybackSnapshot(
          queue: [track('a')],
          index: 0,
          mode: PlayMode.listLoop,
        ),
      );
      await loadPlaybackSnapshot(database: db);
      final row = await (db.select(
        db.snapshots,
      )..where((s) => s.kind.equals('playback'))).getSingleOrNull();
      expect(row, isNotNull, reason: '迁移不能把旧数据变成不可回退');
    });

    test('新表已有数据时不看旧行（旧行只是留档）', () async {
      await writeLegacyRow(
        PlaybackSnapshot(
          queue: [track('stale')],
          index: 0,
          mode: PlayMode.listLoop,
        ),
      );
      await savePlaybackSnapshot(
        PlaybackSnapshot(
          queue: [track('live')],
          index: 0,
          mode: PlayMode.listLoop,
        ),
        database: db,
      );

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored!.queue.single.id, 'live');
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
      await (db.update(db.playbackQueue)..where((r) => r.position.equals(1)))
          .write(const PlaybackQueueCompanion(trackJson: Value('{坏数据')));

      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.map((t) => t.id), ['a', 'c']);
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

    test('导入会同时写旧行，回退旧版本仍可读', () async {
      final sections = LibraryBackupSections(db);
      await sections.importPlayback(
        PlaybackSnapshot(
          queue: [track('a')],
          index: 0,
          mode: PlayMode.listLoop,
        ).toJson(),
      );
      final row = await (db.select(
        db.snapshots,
      )..where((s) => s.kind.equals('playback'))).getSingleOrNull();
      expect(row, isNotNull);
      expect(jsonDecode(row!.payload)['queue'], isNotEmpty);
    });

    test('旧备份（没有 schemaVersion 的队列）也能导入', () async {
      final sections = LibraryBackupSections(db);
      await sections.importPlayback({
        'queue': [
          {
            'id': 'legacy',
            'title': '老歌',
            'artists': ['老歌手'],
          },
        ],
        'index': 0,
        'mode': 'listLoop',
        'positionMs': 500,
      });
      final restored = await loadPlaybackSnapshot(database: db);
      expect(restored, isNotNull);
      expect(restored!.queue.single.title, '老歌');
      expect(restored.position, const Duration(milliseconds: 500));
    });

    test('损坏的备份 payload 不写入任何数据', () async {
      final sections = LibraryBackupSections(db);
      await sections.importPlayback({'queue': 'not a list'});
      expect(await loadPlaybackSnapshot(database: db), isNull);
    });
  });
}
