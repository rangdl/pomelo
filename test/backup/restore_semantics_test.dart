import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

import 'dart:io';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 跨设备恢复：勾选即全量恢复，未勾选即清空。
///
/// 媒体库与收藏/播放记录用同一套数字 `tracks.id`，恢复时原样写回，
/// 不做 identity 对齐、不做增量合并。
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
    title: title ?? sourceId,
    artists: const ['歌手'],
    trackSources: [
      TrackSource(id: sourceId, pluginId: 'pm.demo', sourceKey: 'kg'),
    ],
  );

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

  test('导出带媒体库数字 id、收藏 position 与播放记录字段', () async {
    final saved = await library.addFavorite(track('a'));
    final id = saved.id!;
    await library.recordPlay(
      trackId: id,
      playedAt: DateTime(2026, 3, 7, 12),
      listened: const Duration(seconds: 40),
      validPlay: true,
    );

    final bundle = await repo.export({'library', 'favorites', 'history'});
    final lib = bundle.typedJsonOf<Map>('library.json')!;
    expect((lib['tracks'] as List).single as Map, containsPair('id', id));
    final fav = (bundle.typedJsonOf<List>('favorites.json')!).single as Map;
    expect(fav['trackId'], id);
    final hist = (bundle.typedJsonOf<List>('history.json')!).single as Map;
    expect(hist['trackId'], id);
    expect(hist['playedAt'], isA<int>());
    expect(hist['listenedMs'], 40000);
  });

  test('跨设备恢复后曲库、收藏与播放记录与备份完全一致', () async {
    final a = await library.addFavorite(track('a'));
    final b = await library.addFavorite(track('b'));
    await library.recordPlay(
      trackId: b.id!,
      playedAt: DateTime(2026, 3, 7, 12),
      listened: const Duration(seconds: 30),
      validPlay: true,
    );
    final bundle = await repo.export({'library', 'favorites', 'history'});

    final srcTracks = await trackRows(db);
    final srcFav = await (db.select(
      db.trackUserState,
    )..where((s) => s.loved.equals(true))).get();

    final other = otherDevice();
    addTearDown(other.db.close);
    final result = await other.backup.import(
      bundle,
      sections: {'library', 'favorites', 'history'},
    );
    expect(result.failed, isEmpty);

    expect(await trackRows(other.db), srcTracks, reason: '曲目行逐条一致');
    final otherFav = await (other.db.select(
      other.db.trackUserState,
    )..where((s) => s.loved.equals(true))).get();
    expect(
      otherFav.map((r) => '${r.trackId}:${r.favoritePosition}'),
      srcFav.map((r) => '${r.trackId}:${r.favoritePosition}'),
    );
    final otherHist = await other.db.select(other.db.playHistory).get();
    expect(otherHist.single.trackId, b.id);
    expect(a.id, isNotNull);
  });

  test('恢复是全量替换：目标设备本地独有的收藏会消失', () async {
    await library.addFavorite(track('backup-only'));
    final bundle = await repo.export({'library', 'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    await other.repo.addFavorite(track('local-only'));
    expect(await trackRows(other.db), hasLength(1));

    await other.backup.import(bundle, sections: {'library', 'favorites'});

    final fav = await other.repo.loadFavorites();
    expect(fav.map((t) => t.primarySource!.id), ['backup-only']);
    expect(await trackRows(other.db), hasLength(1), reason: '本地独有的曲目也要清掉');
  });

  test('未勾选范围清空：只恢复 favorites 时本地 history 被清空', () async {
    await library.addFavorite(track('fav'));
    final bundle = await repo.export({'library', 'favorites'});

    final other = otherDevice();
    addTearDown(other.db.close);
    final saved = await other.repo.addFavorite(track('local-hist'));
    await other.repo.recordPlay(
      trackId: saved.id!,
      playedAt: DateTime.now(),
      listened: const Duration(seconds: 30),
    );

    await other.backup.import(bundle, sections: {'library', 'favorites'});

    expect(await other.repo.loadHistory(), isEmpty, reason: '未勾选范围清空');
    final fav = await other.repo.loadFavorites();
    expect(fav.map((t) => t.primarySource!.id), ['fav']);
  });

  test('旧格式包（format < 4）被拒绝', () {
    final manifest = BackupManifest(
      format: 3,
      createdAt: DateTime.now(),
      appVersion: '1',
      os: 'test',
      entries: const [],
    );
    expect(
      () => BackupManifest.decode(manifest.encode()),
      throwsA(isA<BackupFormatException>()),
    );
  });
}
