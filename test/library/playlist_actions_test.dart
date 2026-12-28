import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/presentation/playlist_providers.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 歌单 UI 层状态（providers + [PlaylistActions]）：
/// 创建 / 重命名 / 加曲（含未入库曲目）/ 去重 / 移除 / 排序 / 软删除。
void main() {
  late LibraryDatabase db;
  late ProviderContainer container;

  setUp(() {
    db = LibraryDatabase.memory();
    container = ProviderContainer(
      overrides: [libraryDatabaseProvider.overrideWithValue(db)],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  /// 未入库的宿主曲目（只有来源，没有本地 id）。
  Track track(String id) => Track(
    title: '歌曲 $id',
    trackSources: [TrackSource(id: id, pluginId: 'p', sourceKey: 'kw')],
  );

  Future<int> createPlaylist(String name) =>
      container.read(playlistsProvider.notifier).create(name);

  Future<List<PlaylistRow>> playlists() =>
      container.read(playlistsProvider.future);

  Future<List<String>> trackIdsOf(int playlistId) async {
    final tracks = await container.read(
      playlistTracksProvider(playlistId).future,
    );
    return [for (final t in tracks) t.primarySource!.id];
  }

  test('创建歌单：出现在列表里，曲目数为 0', () async {
    final id = await createPlaylist('通勤');
    final rows = await playlists();
    expect(rows.single.id, id);
    expect(rows.single.name, '通勤');
    expect(await trackIdsOf(id), isEmpty);
    expect(await container.read(playlistTrackCountsProvider.future), {id: 0});
  });

  test('加曲：未入库曲目自动入库后追加，重复加曲跳过', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);

    final first = await actions.addTracks(id, [track('A'), track('B')]);
    expect(first.added, 2);
    expect(first.duplicate, 0);
    expect(first.failed, 0);
    expect(await trackIdsOf(id), ['A', 'B']);

    // 再加同一首：计入 duplicate，歌单内不重复。
    final again = await actions.addTracks(id, [track('A')]);
    expect(again.added, 0);
    expect(again.duplicate, 1);
    expect(await trackIdsOf(id), ['A', 'B']);

    // 曲目数同步更新。
    expect(await container.read(playlistTrackCountsProvider.future), {id: 2});
  });

  test('加曲：没有播放来源的曲目无法入库，计入 failed 且不影响其它曲目', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);
    final result = await actions.addTracks(id, [
      const Track(title: '没有来源'),
      track('A'),
    ]);
    expect(result.failed, 1);
    expect(result.added, 1);
    expect(await trackIdsOf(id), ['A']);
  });

  test('移除曲目：从歌单消失，剩余顺序保持', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);
    await actions.addTracks(id, [track('A'), track('B'), track('C')]);

    final tracks = await container.read(playlistTracksProvider(id).future);
    await actions.removeTrack(id, tracks[1]);

    expect(await trackIdsOf(id), ['A', 'C']);
    expect(await container.read(playlistTrackCountsProvider.future), {id: 2});
  });

  test('重命名：列表里名称更新', () async {
    final id = await createPlaylist('旧名');
    await container.read(playlistsProvider.notifier).rename(id, '新名');
    expect((await playlists()).single.name, '新名');
  });

  test('排序：把第一首移到末尾', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);
    await actions.addTracks(id, [track('A'), track('B'), track('C')]);

    await actions.reorder(id, 0, 2);
    expect(await trackIdsOf(id), ['B', 'C', 'A']);
  });

  test('清空与软删除：清空只清曲目，删除后歌单不在默认列表里', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);
    await actions.addTracks(id, [track('A'), track('B')]);

    await actions.clear(id);
    expect(await trackIdsOf(id), isEmpty);
    expect((await playlists()).map((p) => p.id), [id]);

    await container.read(playlistsProvider.notifier).delete(id);
    expect(await playlists(), isEmpty);
    // 软删除：行仍在库里，只是 deleted = 1。
    final all = await container
        .read(playlistRepositoryProvider)
        .list(includeDeleted: true);
    expect(all.single.deleted, isTrue);
  });

  test('已入库曲目（带本地 id）加曲不重复入库', () async {
    final id = await createPlaylist('通勤');
    final actions = container.read(playlistActionsProvider);
    await actions.addTracks(id, [track('A')]);

    // 从歌单读回的曲目带本地 id，直接加入另一个歌单应复用同一条 tracks 行。
    final loaded = (await container.read(playlistTracksProvider(id).future))
        .single;
    expect(loaded.id, isNotNull);

    final other = await createPlaylist('另一个');
    final result = await actions.addTracks(other, [loaded]);
    expect(result.added, 1);
    expect(await trackIdsOf(other), ['A']);
    final rows = await db.select(db.tracks).get();
    expect(rows, hasLength(1));
  });
}
