import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 跨设备恢复：**曲库要能与备份完全一致**。
///
/// 这是备份存在的意义——「多设备共用一个曲库」。曾经的实现是「只清空
/// library_entries，曲目一律重新插入」，结果是：
/// - 同一首歌既收藏又历史，恢复后变成两条 tracks 行；
/// - 目标设备已有的歌，恢复后多出一条重复；
/// - 每次恢复都留一批没人引用的孤儿曲目。
///
/// 现在改成「全量替换 + tracks.id 原样写回」，这里钉住这个语义。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;
  late TrackLibraryRepository library;
  late BackupRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_restore_semantics');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    library = TrackLibraryRepository(db);
    repo = BackupRepository(appVersion: '1.0.0+1', database: db);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Track track(String sourceId, {String? title}) => Track(
    id: sourceId,
    title: title ?? sourceId,
    artists: const ['歌手'],
    trackSources: [
      TrackSource(id: sourceId, pluginId: 'pm.demo', sourceKey: 'kg'),
    ],
  );

  /// 目标设备（另一个库）的仓库。
  ({LibraryDatabase db, TrackLibraryRepository repo, BackupRepository backup})
  otherDevice() {
    final d = LibraryDatabase.memory();
    final l = TrackLibraryRepository(d);
    return (
      db: d,
      repo: l,
      backup: BackupRepository(appVersion: '1.0.0+1', database: d),
    );
  }

  Future<List<String>> trackRows(LibraryDatabase d) async {
    final rows = await d.select(d.tracks).get();
    return [for (final r in rows) '${r.id}:${r.title}'];
  }

  test('导出带 tracks.id / position，历史还带 playedAt', () async {
    await library.save(track('a'), kind: 'favorite');
    await library.save(track('b'), kind: 'history');

    final bundle = await repo.export({'favorites', 'history'});
    final fav = (bundle.typedJsonOf<List>('favorites.json')!).single as Map;
    expect(fav['id'], isA<int>());
    expect(fav['position'], 0);
    expect((fav['track'] as Map)['title'], 'a');

    final hist = (bundle.typedJsonOf<List>('history.json')!).single as Map;
    expect(hist['id'], isA<int>());
    expect(hist['playedAt'], isA<int>(), reason: '播放时间必须随备份走');
  });

  test('跨设备恢复后曲库与备份完全一致（id、顺序、历史时间）', () async {
    await library.save(track('a'), kind: 'favorite');
    await library.save(track('b'), kind: 'favorite');
    await library.save(track('c'), kind: 'history');
    final bundle = await repo.export({'favorites', 'history'});

    final srcTracks = await trackRows(db);
    final srcFavPos = await (_dbEntries(db, 'favorite'));
    final srcHist = await (_dbEntries(db, 'history'));

    // 换一台「全新设备」恢复。
    final other = otherDevice();
    addTearDown(other.db.close);
    await other.backup.import(bundle);

    expect(await trackRows(other.db), srcTracks, reason: '曲目行必须逐条一致');
    expect(await _dbEntries(other.db, 'favorite'), srcFavPos);
    expect(await _dbEntries(other.db, 'history'), srcHist);
  });

  test('同一首歌既收藏又历史 → 恢复后仍是一行曲目', () async {
    await library.save(track('same'), kind: 'favorite');
    await library.save(track('same'), kind: 'history');
    expect(await trackRows(db), hasLength(1), reason: '源设备本来就只有一行');

    final bundle = await repo.export({'favorites', 'history'});
    final other = otherDevice();
    addTearDown(other.db.close);
    await other.backup.import(bundle);

    expect(
      await trackRows(other.db),
      hasLength(1),
      reason: '恢复后不能变成两行（曾经就是在这里重复的）',
    );
    final fav = await other.repo.loadLibrary('favorite');
    final hist = await other.repo.loadLibrary('history');
    expect(fav.single.primarySource!.id, 'same');
    expect(hist.single.primarySource!.id, 'same');
  });

  test('恢复是全量替换：目标设备本地独有的收藏会消失', () async {
    await library.save(track('backup-only'), kind: 'favorite');
    final bundle = await repo.export({'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.repo.save(track('local-only'), kind: 'favorite');
    expect(await trackRows(other.db), hasLength(1));

    await other.backup.import(bundle);

    final fav = await other.repo.loadLibrary('favorite');
    expect(fav.map((t) => t.primarySource!.id), ['backup-only']);
    expect(
      await trackRows(other.db),
      hasLength(1),
      reason: '本地独有的曲目也要清掉，不能留成孤儿',
    );
  });

  test('只恢复 favorites 时，本地 history 保持原样且不被误删', () async {
    await library.save(track('fav'), kind: 'favorite');
    final bundle = await repo.export({'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.repo.save(track('local-hist'), kind: 'history');

    await other.backup.import(bundle, sections: {'favorites'});

    final hist = await other.repo.loadLibrary('history');
    expect(hist.map((t) => t.primarySource!.id), [
      'local-hist',
    ], reason: '没选中的范围必须原样保留');
    final fav = await other.repo.loadLibrary('favorite');
    expect(fav.map((t) => t.primarySource!.id), ['fav']);
    // 两首歌都还在（本地历史那首没被当成孤儿删掉）。
    expect(await trackRows(other.db), hasLength(2));
  });

  test('恢复范围与包内内容求交集：包里没有的项不会被恢复', () async {
    await library.save(track('x'), kind: 'favorite');
    final bundle = await repo.export({'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    // 传了 history，但包里根本没有 history。
    final result = await other.backup.import(
      bundle,
      sections: {'favorites', 'history'},
    );
    expect(result.written, ['favorites']);
    expect(result.failed, isEmpty);
  });

  test('旧格式（纯曲目数组、无 id）仍能恢复，id 自动分配', () async {
    final legacy = BackupBundle.fromSections(
      {
        'favorites': [
          {
            'id': 'old-a',
            'title': '旧歌 A',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'old-a', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
          {
            'id': 'old-b',
            'title': '旧歌 B',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'old-b', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
        ],
      },
      contains: ['favorites'],
    );

    final other = otherDevice();
    addTearDown(other.db.close);
    final result = await other.backup.import(legacy);

    expect(result.written, ['favorites']);
    final fav = await other.repo.loadLibrary('favorite');
    expect(fav.map((t) => t.title), ['旧歌 A', '旧歌 B']);
  });

  test('恢复后 search_keys 写好了，曲目能被模糊匹配到', () async {
    await library.save(track('k', title: '晴天'), kind: 'favorite');
    final bundle = await repo.export({'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.backup.import(bundle);

    final keys = await other.db.select(other.db.trackSearchKeys).get();
    expect(keys, hasLength(1));
    expect(keys.single.titleKey.isNotEmpty, isTrue);
  });

  test('恢复后自动分配的新 id 不会撞上写回的旧 id', () async {
    await library.save(track('a'), kind: 'favorite');
    await library.save(track('b'), kind: 'favorite');
    final bundle = await repo.export({'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.backup.import(bundle);
    final afterRestore = await trackRows(other.db);

    // 恢复完再收藏一首新歌：id 必须接在最大值之后，不能复用。
    await other.repo.save(track('new'), kind: 'favorite');
    final rows = await other.db.select(other.db.tracks).get();
    expect(rows, hasLength(3));
    expect(
      rows.map((r) => r.id).toSet(),
      hasLength(3),
      reason: 'id 必须唯一，写回不能破坏自增序列',
    );
    expect(await trackRows(other.db), containsAll(afterRestore));
  });

  test('恢复后 favorites/history 都空时，曲库被清空', () async {
    final empty = BackupBundle.fromSections(
      {'favorites': <Object>[]},
      contains: ['favorites'],
    );

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.repo.save(track('stale'), kind: 'favorite');
    await other.repo.save(track('stale-hist'), kind: 'history');

    await other.backup.import(empty, sections: {'favorites'});

    expect(await other.repo.loadLibrary('favorite'), isEmpty);
    // history 没被选中，仍保留。
    expect(await other.repo.loadLibrary('history'), hasLength(1));
    expect(await trackRows(other.db), hasLength(1), reason: '只剩历史那首');
  });

  test('损坏的单条记录被跳过，其余照常恢复', () async {
    final bundle = BackupBundle.fromSections(
      {
        'favorites': [
          {
            'id': 1,
            'position': 0,
            'track': {'id': '', 'title': '空 id'},
          },
          {
            'id': 2,
            'position': 1,
            'track': {
              'id': 'good',
              'title': '好歌',
              'artists': ['歌手'],
              'trackSources': [
                {'id': 'good', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
              ],
            },
          },
        ],
      },
      contains: ['favorites'],
    );

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.backup.import(bundle);

    final fav = await other.repo.loadLibrary('favorite');
    expect(fav.map((t) => t.title), ['好歌']);
  });
}

/// 读出某个 kind 的 `(trackId, position, playedAt)` 列表，用于比对。
Future<List<String>> _dbEntries(LibraryDatabase db, String kind) async {
  final rows = await db.select(db.libraryEntries).get();
  return [
    for (final r in rows)
      if (r.kind == kind) '${r.trackId}:${r.position}:${r.playedAt}',
  ];
}

// 让 json 解析参与编译检查（有些断言用到 Map 转换）。
// ignore: unused_element
String _jsonOf(Object o) => jsonEncode(o);
