import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/json_to_sqlite_migrator.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

/// 插件与播放快照在升级后必须还在。
///
/// v0.6.0 把这两份数据的**备份**改成读 SQLite，但运行时读写一直停在
/// `plugins.json` / `playback_state.json`；同时迁移器又把这两个文件改名成
/// `*.migrated-v1`，于是插件仓库读到空——升级用户的插件列表整批消失。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('pomelo_legacy_rescue');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    PluginRepository.resetInstance();
    PluginRepository.attachDatabase(db);
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    await db.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<void> writeLegacy(String relative, Object? data) async {
    final file = File(p.join(tmp.path, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode({'schemaVersion': 1, 'data': data}));
  }

  test('升级迁移跑完后，插件与播放快照都还在', () async {
    await writeLegacy('plugins/plugins.json', [
      {
        'id': 'pm:demo',
        'name': '演示插件',
        'platform': 'demo',
        'version': '1.0.0',
        'source': '// js',
        'auth': {
          'credentials': {'token': 'secret-token'},
        },
      },
    ]);
    await writeLegacy('playback_state.json', {
      'queue': [
        {
          'id': 'a',
          'title': '歌',
          'artists': ['歌手'],
        },
      ],
      'index': 0,
      'mode': 'listLoop',
      'positionMs': 1234,
    });

    final result = await JsonToSqliteMigrator(db, appSupportDir: tmp).run();
    expect(result.plugins, 1);

    // 不再归档这两个文件：回退旧版本的用户仍能读到自己的数据。
    expect(File(p.join(tmp.path, 'plugins/plugins.json')).existsSync(), isTrue);
    expect(File(p.join(tmp.path, 'playback_state.json')).existsSync(), isTrue);

    final repo = await PluginRepository.open();
    expect(repo.plugins, hasLength(1));
    expect(repo.plugins.single.auth, isNotNull);

    final snap = await loadPlaybackSnapshot(database: db);
    expect(snap, isNotNull);
    expect(snap!.position, const Duration(milliseconds: 1234));
  });

  test('旧版本已把 plugins.json 归档成 .migrated-v1，也能救回来', () async {
    // 模拟 v0.6.0~v0.8.2 的真实现场：迁移跑过、文件被改名、库里是空表。
    final file = File(p.join(tmp.path, 'plugins/plugins.json'));
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'data': [
          {'id': 'pm:kept', 'name': '留档插件', 'source': '// js'},
        ],
      }),
    );
    await file.rename('${file.path}.migrated-v1');

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((e) => e.id), ['pm:kept']);
  });

  test('库里有数据时不会被旧文件覆盖（旧文件只是回退用的留档）', () async {
    // 库里已有一条记录，磁盘上还躺着一份更旧的 plugins.json。
    await writeLegacy('plugins/plugins.json', [
      {'id': 'pm:stale', 'name': '旧的那份', 'source': '// old'},
    ]);
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm:live',
            payload: jsonEncode({
              'id': 'pm:live',
              'name': '库里的',
              'source': '// new',
            }),
            position: const Value(0),
          ),
        );

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((e) => e.id), ['pm:live']);
  });

  test('用户删光插件后，旧文件不会把删掉的插件变回来', () async {
    // 第一次启动：从旧文件抢救进库，并打上「已抢救」标记。
    await writeLegacy('plugins/plugins.json', [
      {'id': 'pm:old', 'name': '旧插件', 'source': '// js'},
    ]);
    final first = await PluginRepository.open();
    expect(first.plugins.map((e) => e.id), ['pm:old']);

    // 用户主动卸载这个插件。
    await first.remove('pm:old');
    expect(first.plugins, isEmpty);

    // 重启：旧文件仍在，但不能把已删的插件复活。
    PluginRepository.resetInstance();
    final second = await PluginRepository.open();
    expect(second.plugins, isEmpty);
  });
}
