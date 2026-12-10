import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 把 ApplicationSupport 目录指向临时目录，便于在测试里读写真实文件
/// （settings.json / fonts 仍是文件）。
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
  late TrackLibraryRepository library;
  late BackupRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_backup_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    library = TrackLibraryRepository(db);
    repo = BackupRepository(appVersion: '0.1.18+19', database: db);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Track track(String sourceId, {String title = '歌'}) => Track(
    id: sourceId,
    title: title,
    artists: const ['歌手'],
    trackSources: [
      TrackSource(id: sourceId, pluginId: 'pm.demo', sourceKey: 'kg'),
    ],
  );

  /// 写入一个已包了 schemaVersion 的 JsonFileStore 格式文件（设置/字体用）。
  Future<void> seed(String relative, dynamic data) async {
    final f = File('${tmp.path}/$relative');
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode({'schemaVersion': 1, 'data': data}));
  }

  Future<dynamic> readBack(String relative) async {
    final f = File('${tmp.path}/$relative');
    if (!await f.exists()) return null;
    final raw = jsonDecode(await f.readAsString());
    return (raw as Map)['data'];
  }

  test('export 只包含选中的范围，且剔除 settings 里的 webdav 配置', () async {
    await seed('settings.json', {
      'themeMode': 'dark',
      'webdav': {'baseUrl': 'https://x', 'username': 'u'},
    });
    await library.save(track('a'), kind: 'favorite');
    await library.save(track('b'), kind: 'history');

    final bundle = await repo.export({'settings', 'favorites'});
    expect(bundle.contains, containsAll(['settings', 'favorites']));
    expect(bundle.contains.contains('history'), isFalse);
    // webdav 配置被剔除。
    final settings = bundle.sections['settings'] as Map;
    expect(settings.containsKey('webdav'), isFalse);
    expect(settings['themeMode'], 'dark');
    // 收藏来自 SQLite，导出成与旧格式一致的曲目数组。
    final favorites = bundle.sections['favorites'] as List;
    expect(favorites.single['title'], '歌');
  });

  test('import 覆盖选中范围，并保留本地 webdav 配置', () async {
    // 本地已有 webdav 配置 + 旧主题。
    await seed('settings.json', {
      'themeMode': 'light',
      'webdav': {'baseUrl': 'https://local', 'username': 'me'},
    });

    // 备份里是 dark 主题、有收藏、但没有 webdav。
    final bundle = BackupBundle(
      manifest: BackupManifest(
        format: BackupBundle.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        contains: ['settings', 'favorites'],
      ),
      sections: {
        'settings': {'themeMode': 'dark'},
        'favorites': [
          {
            'id': 'restored',
            'title': '恢复的歌',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'restored', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
        ],
      },
    );

    final result = await repo.import(bundle);
    expect(result.written, containsAll(['settings', 'favorites']));
    expect(result.failed, isEmpty);

    final settings = await readBack('settings.json') as Map;
    expect(settings['themeMode'], 'dark'); // 来自备份
    expect((settings['webdav'] as Map)['baseUrl'], 'https://local'); // 本地保留

    final favorites = await library.loadLibrary('favorite');
    expect(favorites.single.title, '恢复的歌');
  });

  test('import 只覆盖备份实际包含的项，未包含的保持本地原样', () async {
    await library.save(track('keep'), kind: 'favorite');
    await library.save(track('old'), kind: 'history');

    final bundle = BackupBundle(
      manifest: BackupManifest(
        format: BackupBundle.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        contains: ['history'],
      ),
      sections: {
        'history': [
          {
            'id': 'new',
            'title': '新的历史',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'new', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
        ],
      },
    );

    await repo.import(bundle);
    // favorites 不在备份里，必须保持原样。
    final favorites = await library.loadLibrary('favorite');
    expect(favorites.single.primarySource!.id, 'keep');
    final history = await library.loadLibrary('history');
    expect(history.single.title, '新的历史');
  });

  test('import 写入前在独立目录导出库快照', () async {
    // 同一首歌收藏与历史各一条，确保快照能区分两类。
    await library.save(track('before'), kind: 'favorite');

    final bundle = BackupBundle(
      manifest: BackupManifest(
        format: BackupBundle.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        contains: ['favorites'],
      ),
      sections: {
        'favorites': [
          {
            'id': 'after',
            'title': '改后',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'after', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
        ],
      },
    );
    await repo.import(bundle);

    // 快照放在 backup_restore_tmp/ 下，而不是业务文件旁边：字体恢复会清空
    // 整个 fonts/ 目录，快照若在同一目录会被删掉，回滚就无从谈起。
    final snapshot = File('${tmp.path}/backup_restore_tmp/library.json');
    expect(await snapshot.exists(), isTrue);
    final raw = jsonDecode(await snapshot.readAsString()) as Map;
    final favorites = raw['favorites'] as List;
    expect(favorites.single['title'], '歌');
  });

  test('export 剔除插件登录凭证，其余字段原样保留', () async {
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm:demo',
            payload: jsonEncode({
              'id': 'pm:demo',
              'name': '演示插件',
              'enabled': true,
              'settings': {'a': 1},
              'auth': {
                'credentials': {'token': 'secret-token', 'uid': '42'},
                'profile': {'nickname': 'me'},
              },
            }),
          ),
        );

    final bundle = await repo.export({'plugins'});
    final plugins = bundle.sections['plugins'] as List;
    final record = plugins.single as Map;

    // 凭证必须被清空；其余插件配置照常备份。
    expect(record['auth'], isNull);
    expect(record['name'], '演示插件');
    expect(record['enabled'], isTrue);
    expect(record['settings'], {'a': 1});
    // 整个包里不应出现凭据内容。
    expect(jsonEncode(bundle.encode()), isNot(contains('secret-token')));
  });

  test('显式开启 includeCredentials 时，插件凭证随备份一起导出', () async {
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm:demo',
            payload: jsonEncode({
              'id': 'pm:demo',
              'name': '演示插件',
              'auth': {
                'credentials': {'token': 'secret-token'},
                'profile': {'nickname': 'me'},
              },
            }),
          ),
        );

    final bundle = await repo.export({'plugins'}, includeCredentials: true);
    final record = (bundle.sections['plugins'] as List).single as Map;
    expect((record['auth'] as Map)['credentials'], {'token': 'secret-token'});
  });

  test('播放快照从 SQLite 导出与导入', () async {
    // 快照现在拆成 playback_queue / playback_cursors 两张表，
    // 导出走 loadPlaybackSnapshot；这里直接写新表结构。
    await savePlaybackSnapshot(
      const PlaybackSnapshot(
        queue: [
          Track(
            id: 'demo',
            title: '演示曲目',
            trackSources: [
              TrackSource(id: 'demo', pluginId: 'pm:demo', sourceKey: 'kg'),
            ],
          ),
        ],
        index: 0,
        mode: PlayMode.listLoop,
      ),
      database: db,
    );

    final bundle = await repo.export({'playback'});
    final playback = bundle.sections['playback'] as Map;
    expect(playback['mode'], 'listLoop');

    final incoming = BackupBundle(
      manifest: BackupManifest(
        format: BackupBundle.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        contains: ['playback'],
      ),
      sections: {
        'playback': {
          'index': 0,
          'mode': 'singleLoop',
          'queue': [
            {
              'id': 'demo',
              'title': '演示曲目',
              'artists': <String>[],
              'trackSources': [
                {'id': 'demo', 'pluginId': 'pm:demo', 'sourceKey': 'kg'},
              ],
            },
          ],
        },
      },
    );
    await repo.import(incoming);
    final restored = await loadPlaybackSnapshot(database: db);
    expect(restored!.mode, PlayMode.singleLoop);
    expect(restored.queue.single.id, 'demo');
  });
}
