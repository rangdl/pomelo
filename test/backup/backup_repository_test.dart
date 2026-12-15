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
/// （settings.json / fonts / 插件存储仍是文件）。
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

  /// 按 section 取包里那份 JSON 的解析结果。
  Object? jsonOf(BackupBundle bundle, BackupSection section) =>
      bundle.jsonOf('${section.key}.json');

  test('export 只包含选中的范围，且剔除 settings 里的 webdav 配置', () async {
    await seed('settings.json', {
      'themeMode': 'dark',
      'webdav': {'baseUrl': 'https://x', 'username': 'u'},
    });
    await library.addFavorite(track('a'));
    await library.addFavorite(track('b'));

    final bundle = await repo.export({'settings', 'favorites'});
    expect(bundle.contains, containsAll(['settings', 'favorites']));
    expect(bundle.contains.contains('history'), isFalse);
    // webdav 配置被剔除。
    final settings = jsonOf(bundle, BackupSection.settings) as Map;
    expect(settings.containsKey('webdav'), isFalse);
    expect(settings['themeMode'], 'dark');
    // 收藏来自 SQLite，每条带 tracks.id / position 与曲目内容。
    final favorites = jsonOf(bundle, BackupSection.favorites) as List;
    final record = favorites.single as Map;
    expect(record['trackId'], isA<int>());
    expect(record['position'], 0);
  });

  test('每个功能各自落一个文件，不是把所有内容塞进一个 JSON', () async {
    await seed('settings.json', {'themeMode': 'dark'});
    await library.addFavorite(track('a'));
    await library.addFavorite(track('b'));

    final bundle = await repo.export({'settings', 'favorites', 'history'});
    expect(bundle.entries.map((e) => e.path).toSet(), {
      BackupRepository.settingsPath,
      BackupRepository.favoritesPath,
      BackupRepository.historyPath,
    });
    // 每个条目都带自己的 section 与校验和。
    for (final e in bundle.entries) {
      expect(e.section, isNotNull);
      expect(bundle.manifest.entries.any((m) => m.path == e.path), isTrue);
    }
  });

  test('import 覆盖选中范围，并保留本地 webdav 配置', () async {
    // 本地已有 webdav 配置 + 旧主题。
    await seed('settings.json', {
      'themeMode': 'light',
      'webdav': {'baseUrl': 'https://local', 'username': 'me'},
    });

    // 备份里是 dark 主题、有媒体库与收藏、但没有 webdav。
    final bundle = BackupBundle.fromSections(
      {
        'settings': {'themeMode': 'dark'},
        'library': {
          'version': 1,
          'tracks': [
            {
              'id': 1,
              'title': '恢复的歌',
              'artists': ['歌手'],
              'album': '',
              'artwork': '',
              'genre': '',
              'releaseDate': '',
              'createdAt': 1,
              'updatedAt': 1,
            },
          ],
          'sources': [
            {
              'id': 1,
              'trackId': 1,
              'pluginId': 'pm.demo',
              'sourceKey': 'kg',
              'sourceId': 'restored',
              'raw': '{}',
              'matchKind': 'exact',
              'priority': 0,
              'createdAt': 1,
            },
          ],
          'variants': <Object>[],
        },
        'favorites': [
          {'trackId': 1, 'position': 0, 'createdAt': 1},
        ],
      },
      contains: ['settings', 'library', 'favorites'],
    );

    final result = await repo.import(bundle);
    expect(result.written, containsAll(['settings', 'library', 'favorites']));
    expect(result.failed, isEmpty);

    final settings = await readBack('settings.json') as Map;
    expect(settings['themeMode'], 'dark'); // 来自备份
    expect((settings['webdav'] as Map)['baseUrl'], 'https://local'); // 本地保留

    final favorites = await library.loadFavorites();
    expect(favorites.single.title, '恢复的歌');
  });

  test('import 未勾选范围清空：选中 history 时本地 favorites 被清空', () async {
    await library.addFavorite(track('keep'));

    final bundle = BackupBundle.fromSections(
      {
        'library': {
          'version': 1,
          'tracks': [
            {
              'id': 7,
              'title': '新的历史',
              'artists': ['歌手'],
              'album': '',
              'artwork': '',
              'genre': '',
              'releaseDate': '',
              'createdAt': 1,
              'updatedAt': 1,
            },
          ],
          'sources': [
            {
              'id': 7,
              'trackId': 7,
              'pluginId': 'pm.demo',
              'sourceKey': 'kg',
              'sourceId': 'new',
              'raw': '{}',
              'matchKind': 'exact',
              'priority': 0,
              'createdAt': 1,
            },
          ],
          'variants': <Object>[],
        },
        'history': [
          {
            'trackId': 7,
            'playedAt': 1712345678000,
            'listenedMs': 30000,
            'validPlay': true,
            'completed': true,
          },
        ],
      },
      contains: ['library', 'history'],
    );

    await repo.import(bundle);
    expect(await library.loadFavorites(), isEmpty, reason: '未勾选的收藏被清空');
    final history = await library.loadHistory();
    expect(history.single.title, '新的历史');
  });

  test('import 写入前在独立目录导出库快照', () async {
    // 同一首歌收藏与历史各一条，确保快照能区分两类。
    await library.addFavorite(track('before'));

    final bundle = BackupBundle.fromSections(
      {
        'library': {
          'version': 1,
          'tracks': [
            {
              'id': 2,
              'title': '改后',
              'artists': ['歌手'],
              'album': '',
              'artwork': '',
              'genre': '',
              'releaseDate': '',
              'createdAt': 1,
              'updatedAt': 1,
            },
          ],
          'sources': [
            {
              'id': 2,
              'trackId': 2,
              'pluginId': 'pm.demo',
              'sourceKey': 'kg',
              'sourceId': 'after',
              'raw': '{}',
              'matchKind': 'exact',
              'priority': 0,
              'createdAt': 1,
            },
          ],
          'variants': <Object>[],
        },
        'favorites': [
          {'trackId': 2, 'position': 0, 'createdAt': 1},
        ],
      },
      contains: ['library', 'favorites'],
    );
    await repo.import(bundle);

    // 快照放在 backup_restore_tmp/ 下，而不是业务文件旁边：字体恢复会清空
    // 整个 fonts/ 目录，快照若在同一目录会被删掉，回滚就无从谈起。
    final snapshot = File('${tmp.path}/backup_restore_tmp/library.json');
    expect(await snapshot.exists(), isTrue);
    final raw = jsonDecode(await snapshot.readAsString()) as Map;
    final favorites = raw['favorites'] as List;
    expect((favorites.single as Map)['trackId'], isA<int>());
    final librarySnap = raw['library'] as Map;
    expect((librarySnap['tracks'] as List).single as Map, contains('title'));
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
    final plugins = jsonOf(bundle, BackupSection.plugins) as List;
    final record = plugins.single as Map;

    // 凭证必须被清空；其余插件配置照常备份。
    expect(record['auth'], isNull);
    expect(record['name'], '演示插件');
    expect(record['enabled'], isTrue);
    expect(record['settings'], {'a': 1});
    // 整个包里不应出现凭据内容（zip 内容是压缩的，按解包后的原文查）。
    expect(bundle.textOf('plugins.json'), isNot(contains('secret-token')));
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
    final record =
        (jsonOf(bundle, BackupSection.plugins) as List).single as Map;
    expect((record['auth'] as Map)['credentials'], {'token': 'secret-token'});
  });

  test('插件 KV 存储随 plugins 一起备份与恢复', () async {
    // 造一个插件自己的存储文件（真实存储用 base64url 文件名）。
    final storageDir = Directory('${tmp.path}/plugins/storage');
    await storageDir.create(recursive: true);
    await File('${storageDir.path}/cG0tZGVtbw.json').writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'data': {'token': 'abc', 'n': 3},
      }),
    );

    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm:demo',
            payload: jsonEncode({'id': 'pm:demo', 'name': '演示插件'}),
          ),
        );

    final bundle = await repo.export({'plugins'});
    final storageEntries = bundle
        .entriesOf(BackupSection.plugins.key)
        .where((e) => e.path.startsWith('plugin-storage/'))
        .toList();
    expect(storageEntries, hasLength(1), reason: '插件存储必须一起备份');

    // 清空后再恢复，插件存储应回到磁盘。
    await File('${storageDir.path}/cG0tZGVtbw.json').delete();
    await repo.import(bundle);

    final restored = File('${storageDir.path}/cG0tZGVtbw.json');
    expect(await restored.exists(), isTrue);
    expect(jsonDecode(await restored.readAsString()), {
      'schemaVersion': 1,
      'data': {'token': 'abc', 'n': 3},
    });
  });

  test('插件存储恢复只覆盖包内出现的文件，不动其它插件', () async {
    final storageDir = Directory('${tmp.path}/plugins/storage');
    await storageDir.create(recursive: true);
    await File('${storageDir.path}/a.json').writeAsString('{"x":1}');
    await File('${storageDir.path}/b.json').writeAsString('{"y":2}');

    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm:a',
            payload: jsonEncode({'id': 'pm:a', 'name': 'A'}),
          ),
        );

    final bundle = await repo.export({'plugins'});
    // 删掉恢复前的 b.json，它不在这次的备份范围内（人为缩小包）。
    final trimmed = BackupBundle(
      manifest: BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: bundle.manifest.createdAt,
        appVersion: bundle.manifest.appVersion,
        os: bundle.manifest.os,
        entries: [
          for (final e in bundle.manifest.entries)
            if (!e.path.endsWith('/b.json')) e,
        ],
      ),
      entries: [
        for (final e in bundle.entries)
          if (!e.path.endsWith('/b.json')) e,
      ],
    );

    await File('${storageDir.path}/a.json').writeAsString('{"x":999}');
    await repo.import(trimmed);

    expect(jsonDecode(await File('${storageDir.path}/a.json').readAsString()), {
      'x': 1,
    });
    expect(await File('${storageDir.path}/b.json').exists(), isTrue);
  });

  test('播放快照从 SQLite 导出与导入', () async {
    // 快照现在拆成 playback_queue / playback_cursors 两张表，
    // 导出走 loadPlaybackSnapshot；这里直接写新表结构。
    await savePlaybackSnapshot(
      const PlaybackSnapshot(
        queue: [
          Track(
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
    final playback = jsonOf(bundle, BackupSection.playback) as Map;
    expect(playback['mode'], 'listLoop');

    final incoming = BackupBundle.fromSections(
      {
        'playback': {
          'index': 0,
          'mode': 'singleLoop',
          'queue': [
            {
              'id': null,
              'title': '演示曲目',
              'artists': <String>[],
              'trackSources': [
                {'id': 'demo', 'pluginId': 'pm:demo', 'sourceKey': 'kg'},
              ],
            },
          ],
        },
      },
      contains: ['playback'],
    );
    await repo.import(incoming);
    final restored = await loadPlaybackSnapshot(database: db);
    expect(restored!.mode, PlayMode.singleLoop);
    expect(restored.queue.single.primarySource!.id, 'demo');
  });

  test('字体以原始二进制备份，不再 base64 膨胀', () async {
    final fontDir = Directory('${tmp.path}/fonts');
    await fontDir.create(recursive: true);
    final bytes = List<int>.generate(1024, (i) => i % 251);
    await File('${fontDir.path}/custom.ttf').writeAsBytes(bytes);

    final bundle = await repo.export({'font'});
    final entry = bundle.entries.single;
    expect(entry.path, 'fonts/custom.ttf');
    expect(entry.bytes, bytes, reason: '字体应原样存储');

    // 换个字体后恢复，目录里应当只剩备份里那一份。
    await File('${fontDir.path}/other.ttf').writeAsBytes([1, 2, 3]);
    await repo.import(bundle);

    expect(await File('${fontDir.path}/custom.ttf').readAsBytes(), bytes);
    expect(await File('${fontDir.path}/other.ttf').exists(), isFalse);
  });

  test('播放记录全量备份：媒体库与播放记录一起恢复，数字 id 原样保留', () async {
    await library.save(track('placeholder', title: '占位曲目'));
    final saved = await library.save(track('song-a', title: '统计曲目'));
    final localId = saved.track.id!;
    await library.recordPlay(
      trackId: localId,
      playedAt: DateTime(2026, 3, 7, 12),
      listened: const Duration(seconds: 90),
      validPlay: true,
    );

    final bundle = await repo.export({'library', 'history'});
    final lib = jsonOf(bundle, BackupSection.library) as Map;
    expect((lib['tracks'] as List).length, 2);
    expect((lib['sources'] as List).length, 2);
    final history = jsonOf(bundle, BackupSection.history) as List;
    expect(history.length, 1);
    expect((history.single as Map)['trackId'], localId);

    // 换一台设备恢复：曲目与播放记录原样写回，id 保持一致。
    final other = LibraryDatabase.memory();
    addTearDown(other.close);
    final otherLibrary = TrackLibraryRepository(other);
    final otherBackup = BackupRepository(
      appVersion: '0.1.18+19',
      database: other,
    );

    final result = await otherBackup.import(
      bundle,
      sections: {'library', 'history'},
    );
    expect(result.failed, isEmpty);

    final restoredTracks = await other.select(other.tracks).get();
    expect(restoredTracks.map((r) => r.id), containsAll([1, 2]));
    final rows = await other.select(other.playHistory).get();
    expect(rows.single.trackId, localId);
    expect(rows.single.validPlay, isTrue);
    expect((await otherLibrary.loadTrack(localId))?.title, '统计曲目');
  });

  test('恢复是全量替换：未勾选范围清空，勾选范围以备份为准', () async {
    await library.save(track('fav-a'));
    await library.addFavorite(track('fav-a'));
    final bundle = await repo.export({'library', 'favorites'});

    final other = LibraryDatabase.memory();
    addTearDown(other.close);
    final otherLibrary = TrackLibraryRepository(other);
    final otherBackup = BackupRepository(
      appVersion: '0.1.18+19',
      database: other,
    );
    await otherLibrary.addFavorite(track('local-fav'));
    final localTrack = await otherLibrary.save(track('local-history'));
    await otherLibrary.recordPlay(
      trackId: localTrack.track.id!,
      playedAt: DateTime.now(),
      listened: const Duration(seconds: 30),
    );

    await otherBackup.import(bundle, sections: {'library', 'favorites'});

    expect(
      (await otherLibrary.loadFavorites()).map((t) => t.primarySource!.id),
      ['fav-a'],
    );
    // history 未勾选：清空。
    expect(await otherLibrary.loadHistory(), isEmpty);
    expect(
      await otherLibrary.loadFavorites(),
      hasLength(1),
      reason: '本地独有收藏应被全量替换掉',
    );
  });

  test('备份范围默认包含媒体库；导出不含已移除的统计范围', () async {
    final bundle = await repo.export({'library'});
    final lib = jsonOf(bundle, BackupSection.library) as Map;
    expect(lib['tracks'], isEmpty);
    expect(lib['sources'], isEmpty);
    expect(lib['variants'], isEmpty);
  });
}
