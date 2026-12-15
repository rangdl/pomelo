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

/// 部分 section 恢复失败时，回滚范围必须精确到失败的那几项。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;
  late BackupRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_rollback_scope');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    repo = BackupRepository(appVersion: '0.1.18+19', database: db);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('字体恢复失败时，成功恢复的收藏不会被连带回滚', () async {
    // 本地先有一首收藏（快照期会被记下来）。
    final library = TrackLibraryRepository(db);
    await library.addFavorite(
      Track(
        title: '本地原有的收藏',
        artists: const ['歌手'],
        trackSources: [
          TrackSource(
            id: 'keep',
            pluginId: 'pm.demo',
            sourceKey: 'kg',
            raw: const {'id': 'keep'},
          ),
        ],
      ),
    );

    // 字体目录里放个同名目录，让字体写入必失败。
    final fontDir = Directory('${tmp.path}/fonts');
    await fontDir.create(recursive: true);
    await Directory('${fontDir.path}/bad.ttf').create(recursive: true);

    final badFont = BackupEntry(
      path: 'fonts/bad.ttf',
      section: BackupSection.font.key,
      bytes: [9, 9, 9],
    );
    final libEntry = BackupEntry(
      path: 'library.json',
      section: BackupSection.library.key,
      bytes: utf8.encode(
        jsonEncode({
          'version': 1,
          'tracks': [
            {
              'id': 99,
              'title': '备份里的收藏',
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
              'id': 99,
              'trackId': 99,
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
        }),
      ),
    );
    final favorites = BackupEntry(
      path: 'favorites.json',
      section: BackupSection.favorites.key,
      bytes: utf8.encode(
        jsonEncode([
          {'trackId': 99, 'position': 0, 'createdAt': 1},
        ]),
      ),
    );
    final bundle = BackupBundle(
      manifest: BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        entries: [
          BackupManifestEntry.of(libEntry),
          BackupManifestEntry.of(favorites),
          BackupManifestEntry.of(badFont),
        ],
      ),
      entries: [libEntry, favorites, badFont],
    );

    final result = await repo.import(
      bundle,
      sections: {'library', 'favorites', 'font'},
    );
    expect(result.written, contains('favorites'), reason: '收藏应恢复成功');
    expect(result.failed, contains('font'));

    // 关键：字体失败触发的回滚不得把已恢复的收藏退回旧状态。
    final loaded = await library.loadFavorites();
    expect(
      loaded.map((t) => t.title),
      contains('备份里的收藏'),
      reason: '成功恢复的收藏不该被字体失败连累回滚',
    );
  });
}
