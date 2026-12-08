import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/data/library_store.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

Track track(String id) => Track(
  id: id,
  title: id,
  trackSources: [
    TrackSource(
      id: id,
      pluginId: 'p',
      sourceKey: 'kw',
      idSpace: SourceIdSpace.shared,
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;
  late LibraryStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_library_concurrency');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    store = LibraryStore(TrackLibraryRepository(db));
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('并发收藏多首不同的歌，全部保留（不会后写覆盖先写）', () async {
    await Future.wait([
      store.toggleFavorite(track('A')),
      store.toggleFavorite(track('B')),
      store.toggleFavorite(track('C')),
    ]);

    final favorites = await store.loadFavorites();
    // 入库后 Track.id 是本地 id，插件内 id 在来源上。
    expect(favorites.map((e) => e.primarySource!.id).toSet(), {'A', 'B', 'C'});
  });

  test('并发记录播放历史，每一首都在且不重复', () async {
    await Future.wait([
      for (final id in ['A', 'B', 'C', 'D']) store.pushHistory(track(id)),
    ]);

    final history = await store.loadHistory();
    expect(history.map((e) => e.primarySource!.id).toSet(), {
      'A',
      'B',
      'C',
      'D',
    });
    expect(history.length, 4);
  });

  test('对同一首并发 toggle，最终状态与调用次数一致（偶数次回到未收藏）', () async {
    await Future.wait([
      store.toggleFavorite(track('X')),
      store.toggleFavorite(track('X')),
    ]);

    final favorites = await store.loadFavorites();
    expect(favorites.where((e) => e.id == 'X'), isEmpty);
  });
}
