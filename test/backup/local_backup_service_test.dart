import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_archive.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/data/local_backup_service.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 把 ApplicationSupport 目录指向临时目录，便于在测试里读写真实文件。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 本地文件备份（导出 zip / 从 zip 恢复）的单元测试。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;
  late TrackLibraryRepository library;
  late LocalBackupService service;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_local_backup_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    library = TrackLibraryRepository(db);
    service = LocalBackupService(database: db);
    PackageInfo.setMockInitialValues(
      appName: 'pomelo',
      packageName: 'io.github.rangdl.pomelo',
      version: '0.16.1',
      buildNumber: '65',
      buildSignature: '',
    );
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Track track(String sourceId, {String? title}) => Track(
    title: title ?? sourceId,
    artists: const ['歌手'],
    trackSources: [
      TrackSource(id: sourceId, pluginId: 'pm.demo', sourceKey: 'kg'),
    ],
  );

  /// 写入一个已包了 schemaVersion 的 JsonFileStore 格式文件。
  Future<void> seed(String relative, dynamic data) async {
    final f = File('${tmp.path}/$relative');
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode({'schemaVersion': 1, 'data': data}));
  }

  Future<List<String>> localFavoriteSourceIds() async {
    final list = await library.loadFavorites();
    return [for (final t in list) t.primarySource?.id ?? ''];
  }

  test('导出为可解码的 zip，只包含所选范围并剔除 WebDAV 配置', () async {
    await seed('settings.json', {
      'themeMode': 'dark',
      'webdav': {'baseUrl': 'https://x', 'username': 'u'},
    });
    await library.addFavorite(track('a'));

    final bytes = await service.export(sections: {'settings', 'favorites'});
    expect(BackupArchive.looksLikeZip(bytes), isTrue);

    final bundle = service.decode(bytes);
    expect(bundle.contains, containsAll(['settings', 'favorites']));
    expect(bundle.contains, isNot(contains('history')));

    final settings =
        bundle.jsonOf(BackupRepository.settingsPath) as Map<String, dynamic>;
    expect(settings.containsKey('webdav'), isFalse);
    expect(settings['themeMode'], 'dark');
  });

  test('导出 → 修改本地 → 恢复往返，内容回到导出时状态', () async {
    await library.addFavorite(track('local-backup'));
    final bytes = await service.export(sections: {'library', 'favorites'});
    final bundle = service.decode(bytes);

    // 导出后本地改成别的收藏，再恢复应回到导出时的内容。
    await library.clearFavorites();
    await library.addFavorite(track('after-export'));
    expect(await localFavoriteSourceIds(), ['after-export']);

    final result = await service.restoreBundle(
      bundle,
      sections: {'library', 'favorites'},
    );
    expect(result.failed, isEmpty);
    expect(result.written, containsAll(['library', 'favorites']));
    expect(await localFavoriteSourceIds(), ['local-backup']);
  });

  test('默认不导出插件登录凭证，显式开启后才包含', () async {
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

    final stripped = service.decode(
      await service.export(sections: {'plugins'}),
    );
    final strippedRecord =
        (stripped.jsonOf('plugins.json') as List).single as Map;
    expect(strippedRecord['auth'], isNull);
    expect(stripped.textOf('plugins.json'), isNot(contains('secret-token')));

    final included = service.decode(
      await service.export(sections: {'plugins'}, includeCredentials: true),
    );
    final includedRecord =
        (included.jsonOf('plugins.json') as List).single as Map;
    expect((includedRecord['auth'] as Map)['credentials'], {
      'token': 'secret-token',
    });
  });

  test('损坏或非备份文件解析时抛可读的 BackupFormatException', () async {
    expect(
      () => service.decode(utf8.encode('这不是备份文件')),
      throwsA(
        isA<BackupFormatException>().having(
          (e) => e.message,
          'message',
          contains('不是有效的'),
        ),
      ),
    );
  });

  test('恢复失败时返回 failed 并回滚本地媒体库', () async {
    // 本地先有一首收藏（同时进入媒体库）。
    await library.addFavorite(track('keep'));
    expect(await db.select(db.tracks).get(), hasLength(1));

    // 造一个结构非法的媒体库包：两条曲目撞同一个主键，导入事务会失败。
    final badBundle = BackupBundle.fromSections(
      {
        'library': {
          'tracks': [
            {'id': 1, 'title': '坏曲目一'},
            {'id': 1, 'title': '坏曲目二'},
          ],
          'track_sources': <Object>[],
          'track_variants': <Object>[],
        },
      },
      contains: ['library'],
    );
    final bundle = service.decode(BackupArchive.encode(badBundle));

    final result = await service.restoreBundle(bundle, sections: {'library'});
    expect(result.failed, contains('library'));

    // 失败后回滚：本地原有的曲目还在，没有被坏包清空。
    final tracks = await db.select(db.tracks).get();
    expect(tracks, hasLength(1));
    expect(tracks.single.title, 'keep');
  });
}
