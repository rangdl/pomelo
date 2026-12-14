import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/json_to_sqlite_migrator.dart';

/// 迁移器测试：旧 JSON → SQLite。
///
/// 重点验证幂等、旧格式兼容、以及「不删原文件，改名留档」。
void main() {
  late Directory tmp;
  late LibraryDatabase db;
  late JsonToSqliteMigrator migrator;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_migrator');
    db = LibraryDatabase.memory();
    migrator = JsonToSqliteMigrator(db, appSupportDir: tmp);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> writeJson(String relative, Object? data) async {
    final file = File(p.join(tmp.path, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode({'schemaVersion': 1, 'data': data}));
  }

  test('空目录：标记写入、不报错', () async {
    final result = await migrator.run();
    expect(result.ran, isTrue);
    expect(result.total, 0);
    // 第二次必须跳过。
    final again = await migrator.run();
    expect(again.skipped, isTrue);
  });

  test('新格式收藏与历史迁入，来源结构保留', () async {
    await writeJson('favorites.json', {
      'schemaVersion': 2,
      'items': [
        {
          'id': 'abc',
          'title': '晴天',
          'artists': ['周杰伦'],
          'album': '叶惠美',
          'duration': 269000,
          'trackSources': [
            {
              'id': 'abc',
              'pluginId': 'pm.kugou',
              'sourceKey': 'kg',
              'raw': {'hash': 'abc'},
              'variants': [
                {'qualityKey': '320k', 'bitrate': 320, 'format': 'mp3'},
              ],
            },
          ],
        },
      ],
    });
    await writeJson('history.json', {
      'schemaVersion': 2,
      'items': [
        {
          'id': 'h1',
          'title': '夜曲',
          'artists': ['周杰伦'],
        },
      ],
    });

    final result = await migrator.run();
    expect(result.favorites, 1);
    expect(result.history, 1);

    final favorites = await db.select(db.libraryEntries).get();
    expect(favorites.where((e) => e.kind == 'favorite').length, 1);
    expect(favorites.where((e) => e.kind == 'history').length, 1);

    // 两条曲目各带一条来源：收藏那条有 kg/320k，历史那条只有 id/title。
    final sources = await db.select(db.trackSources).get();
    expect(sources.length, 2);
    final kg = sources.where((s) => s.sourceKey == 'kg').toList();
    expect(kg.length, 1);
    final variants = await db.select(db.trackVariants).get();
    expect(variants.single.qualityKey, '320k');
  });

  test('旧扁平格式（identity 字段）能迁入，identity 被重算后忽略', () async {
    await writeJson('favorites.json', [
      {
        'id': 'abc',
        'title': '晴天',
        'artists': ['周杰伦'],
        'pluginId': 'pm.kugou',
        'sourceKey': 'kg',
        'identity': 'kg:abc',
        'raw': {'hash': 'abc'},
      },
    ]);

    final result = await migrator.run();
    expect(result.favorites, 1);

    final sources = await db.select(db.trackSources).get();
    expect(sources.single.sourceKey, 'kg');
    // 旧 identity 不落库：库表里只有 pluginId/sourceKey/sourceId。
    expect(sources.single.sourceId, 'abc');
  });

  test('更旧的插件形状数据能迁入', () async {
    await writeJson('history.json', [
      {'id': '42', 'title': 'a', '_pluginId': 'lx', '_identity': 'lx:42'},
    ]);
    final result = await migrator.run();
    expect(result.history, 1);
    final sources = await db.select(db.trackSources).get();
    expect(sources.single.pluginId, 'lx');
  });

  test('迁移后写入 track_search_keys，迁入的曲目能参与模糊匹配', () async {
    await writeJson('favorites.json', [
      {
        'id': 'abc',
        'title': '晴天',
        'artists': ['周杰伦'],
        'pluginId': 'pm.kugou',
        'sourceKey': 'kg',
        'raw': {'hash': 'abc'},
      },
      {
        'id': 'xyz',
        'title': '夜曲',
        'artists': ['周杰伦'],
        'pluginId': 'pm.qq',
        'sourceKey': 'tx',
        'raw': {'songmid': 'xyz'},
      },
    ]);

    final result = await migrator.run();
    expect(result.favorites, 2);

    // 每首迁入的曲目都必须有匹配键，否则入库的候选裁剪永远查不到它，
    // 用户会看到同一首歌在收藏里是旧的、搜索里是新的两份。
    final keys = await db.select(db.trackSearchKeys).get();
    expect(keys.length, 2);
    for (final row in keys) {
      expect(row.titleKey, isNotEmpty, reason: 'titleKey 为空会导致候选裁剪失效');
      expect(row.artistKey, isNotEmpty);
      expect(row.titleFirstChar, isNotEmpty);
    }
    expect(keys.map((k) => k.titleKey).toSet(), {'晴天', '夜曲'});
  });

  test('插件记录整条 JSON 迁入并保留 enabled', () async {
    await writeJson('plugins/plugins.json', [
      {
        'id': 'pm.demo',
        'name': 'Demo',
        'platform': 'Demo',
        'version': '1.0.0',
        'enabled': false,
        'source': 'console.log(1)',
      },
    ]);
    final result = await migrator.run();
    expect(result.plugins, 1);
    final row = (await db.select(db.plugins).get()).single;
    expect(row.id, 'pm.demo');
    expect(row.enabled, isFalse);
  });

  test('播放快照迁入 snapshots 表', () async {
    await writeJson('playback_state.json', {
      'schemaVersion': 2,
      'queue': [],
      'index': 0,
      'mode': 'listLoop',
    });
    final result = await migrator.run();
    expect(result.playback, isTrue);
    final row = (await db.select(db.snapshots).get()).single;
    expect(row.kind, 'playback');
    expect(row.payload, contains('listLoop'));
  });

  test('原文件改名为 .migrated-v1，不删除', () async {
    await writeJson('favorites.json', [
      {
        'id': 'abc',
        'title': '晴天',
        'artists': ['周杰伦'],
      },
    ]);
    await migrator.run();

    final original = File(p.join(tmp.path, 'favorites.json'));
    final archived = File('${original.path}.migrated-v1');
    expect(await original.exists(), isFalse);
    expect(await archived.exists(), isTrue);
  });

  test('幂等：第二次运行不重复插入', () async {
    await writeJson('favorites.json', [
      {
        'id': 'abc',
        'title': '晴天',
        'artists': ['周杰伦'],
      },
    ]);
    await migrator.run();
    final again = await migrator.run();
    expect(again.skipped, isTrue);
    expect((await db.select(db.tracks).get()).length, 1);
  });

  test('损坏的曲目条目单独跳过，不连累其它', () async {
    await writeJson('favorites.json', [
      {
        'id': 'ok',
        'title': '正常',
        'artists': ['A'],
      },
      {'title': '缺 id'}, // id 为空 → 无法建来源，跳过
    ]);
    final result = await migrator.run();
    expect(result.favorites, 1);
    expect((await db.select(db.tracks).get()).length, 1);
  });
}
