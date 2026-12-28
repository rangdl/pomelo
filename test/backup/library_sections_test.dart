import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 备份 section 的写入语义。
void main() {
  late LibraryDatabase db;
  late LibraryBackupSections sections;

  setUp(() {
    db = LibraryDatabase.memory();
    sections = LibraryBackupSections(db);
  });

  tearDown(() => db.close());

  test('恢复插件：中途失败时整体回滚，旧列表原样保留', () async {
    // 先有一份可用的旧插件列表。
    await sections.importPlugins([
      {'id': 'pm.keep', 'name': '保留的插件', 'enabled': true},
    ]);
    expect((await db.select(db.plugins).get()).length, 1);

    // 第二条的 payload 里塞一个不可 JSON 序列化的值，写入会抛错。
    // 当前实现先删后插，抛错时旧列表已被删掉，用户就只剩半套插件。
    await expectLater(
      sections.importPlugins([
        {'id': 'pm.new-1', 'name': '新的', 'enabled': true},
        {'id': 'pm.new-2', 'name': '坏的', 'bad': Object()},
      ]),
      throwsA(isA<Object>()),
    );

    // 关键：旧列表必须还在，而不是被清空或只写进一半。
    final rows = await db.select(db.plugins).get();
    expect(rows.length, 1, reason: '失败应整体回滚，而不是留下半套插件');
    expect(rows.single.id, 'pm.keep');
  });

  test('恢复插件：成功后按数组顺序写 position', () async {
    await sections.importPlugins([
      {'id': 'pm.a', 'name': 'A', 'enabled': true},
      {'id': 'pm.b', 'name': 'B', 'enabled': false},
    ]);

    final rows = await db.select(db.plugins).get();
    expect(rows.length, 2);
    final byId = {for (final r in rows) r.id: r};
    expect(byId['pm.a']!.position, 0);
    expect(byId['pm.b']!.position, 1);
    expect(byId['pm.b']!.enabled, isFalse);
  });

  test('占位插件行不进备份导出，恢复插件时也不会被误删', () async {
    // 恢复媒体库时来源引用了一个本地没有的插件，会生成占位行。
    final repo = TrackLibraryRepository(db);
    await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'abc', pluginId: 'pm.ghost', sourceKey: 'kg'),
        ],
      ),
    );
    final before = await db.select(db.plugins).get();
    expect(before.map((p) => p.id), contains('pm.ghost'));

    // 导出不包含占位行。
    final exported = await sections.exportPlugins();
    expect(exported, isEmpty, reason: '占位插件不是真实插件，不应出现在备份里');

    // 导入一个真实插件列表：占位行仍保留，来源归属不被 SET NULL 清空。
    await sections.importPlugins([
      {'id': 'pm.real', 'name': '真实插件', 'enabled': true},
    ]);
    final rows = await db.select(db.plugins).get();
    expect(rows.map((p) => p.id).toSet(), {'pm.ghost', 'pm.real'});
    final sources = await db.select(db.trackSources).get();
    expect(sources.single.pluginId, 'pm.ghost', reason: '来源归属必须保留');
  });

  test('清空媒体库时，队列里已入库曲目转存为 track_json，不撞 CHECK 约束', () async {
    final repo = TrackLibraryRepository(db);
    final saved = (await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'abc', pluginId: 'pm.demo', sourceKey: 'kg'),
        ],
      ),
    )).track;
    await savePlaybackSnapshot(
      PlaybackSnapshot(
        queue: [saved],
        index: 0,
        mode: PlayMode.listLoop,
        position: const Duration(seconds: 10),
      ),
      database: db,
    );

    // 清空媒体库不应因 playback_queue_items 的 CHECK 约束失败。
    await sections.clearSection('library');

    final queue = await db.select(db.playbackQueueItems).get();
    expect(queue.single.trackId, isNull);
    expect(queue.single.trackJson, isNotNull);
    expect(queue.single.trackJson, contains('晴天'));
  });

  test('恢复媒体库时队列随备份保留 trackId，恢复后仍能读回播放快照', () async {
    final repo = TrackLibraryRepository(db);
    final saved = (await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'abc', pluginId: 'pm.demo', sourceKey: 'kg'),
        ],
      ),
    )).track;
    await savePlaybackSnapshot(
      PlaybackSnapshot(queue: [saved], index: 0, mode: PlayMode.listLoop),
      database: db,
    );
    final library = await sections.exportLibrary();

    // 导入媒体库不应抛 CHECK 异常。
    await sections.importLibrary(library);

    final queue = await db.select(db.playbackQueueItems).get();
    expect(queue.single.trackId, saved.id);
    final snapshot = await loadPlaybackSnapshot(database: db);
    expect(snapshot, isNotNull);
    expect(snapshot!.queue.single.title, '晴天');
  });
}
