import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../plugins/presentation/library_providers.dart';
import '../data/database.dart';
import '../data/playlist_repository.dart';

/// 歌单仓库（drift `playlists` / `playlist_items`）。
final playlistRepositoryProvider = Provider<PlaylistRepository>((ref) {
  return PlaylistRepository(ref.watch(libraryDatabaseProvider));
});

/// 歌单列表（默认不含已软删除的歌单）。
class PlaylistsNotifier extends AsyncNotifier<List<PlaylistRow>> {
  @override
  Future<List<PlaylistRow>> build() {
    return ref.watch(playlistRepositoryProvider).list();
  }

  Future<void> _reload() async {
    state = AsyncData(await ref.read(playlistRepositoryProvider).list());
  }

  /// 新建歌单，返回新歌单 id。
  Future<int> create(String name) async {
    final id = await ref.read(playlistRepositoryProvider).create(name: name);
    await _reload();
    return id;
  }

  /// 重命名歌单。
  Future<void> rename(int id, String name) async {
    await ref.read(playlistRepositoryProvider).rename(id, name);
    await _reload();
  }

  /// 软删除歌单（仓库层只置 `deleted = 1`，曲目项保留）。
  Future<void> delete(int id) async {
    await ref.read(playlistRepositoryProvider).softDelete(id);
    await _reload();
  }
}

final playlistsProvider =
    AsyncNotifierProvider<PlaylistsNotifier, List<PlaylistRow>>(
      PlaylistsNotifier.new,
    );

/// 歌单内的曲目（按歌单内顺序）。
final playlistTracksProvider = FutureProvider.family<List<Track>, int>((
  ref,
  playlistId,
) async {
  final repo = ref.watch(playlistRepositoryProvider);
  final library = await ref.watch(trackLibraryRepositoryProvider.future);
  final ids = await repo.trackIds(playlistId);
  final out = <Track>[];
  for (final id in ids) {
    final track = await library.loadTrack(id);
    if (track != null) out.add(track);
  }
  return out;
});

/// 各歌单的曲目数（列表页展示「N 首」）。
final playlistTrackCountsProvider = FutureProvider<Map<int, int>>((ref) async {
  final playlists = await ref.watch(playlistsProvider.future);
  final repo = ref.watch(playlistRepositoryProvider);
  final counts = <int, int>{};
  for (final playlist in playlists) {
    counts[playlist.id] = (await repo.trackIds(playlist.id)).length;
  }
  return counts;
});

/// 批量加曲的结果：新增 / 已在歌单里 / 无法加入（未入库且无法入库）。
class PlaylistAddResult {
  const PlaylistAddResult({
    required this.added,
    required this.duplicate,
    required this.failed,
  });

  final int added;
  final int duplicate;
  final int failed;
}

/// 歌单写操作：加曲 / 移曲 / 排序 / 清空。
///
/// 仓库层（[PlaylistRepository]）保持纯数据操作；这里负责把 UI 传进来的宿主
/// [Track] 换成 `tracks.id`（未入库的先走统一入库管线），并在写完后刷新相关
/// provider，页面不必自己 invalidate。
class PlaylistActions {
  PlaylistActions(this._ref);

  final Ref _ref;

  PlaylistRepository get _repo => _ref.read(playlistRepositoryProvider);

  /// 宿主曲目 → 本地 `tracks.id`；未入库的曲目先入库。
  ///
  /// 没有播放来源的曲目无法入库（`save` 会抛），返回 null 由调用方计入失败。
  Future<int?> _localTrackId(Track track) async {
    final id = track.id;
    if (id != null) return id;
    try {
      final library = await _ref.read(trackLibraryRepositoryProvider.future);
      final saved = await library.save(track);
      return saved.track.id;
    } catch (_) {
      return null;
    }
  }

  /// 批量加入歌单（「加入歌单」/「存为歌单」共用）。
  ///
  /// 已在歌单里的曲目跳过（仓库层 `addTrack` 本身也跳过），返回新增 / 重复 /
  /// 无法加入三类计数，供 UI 给出准确提示。
  Future<PlaylistAddResult> addTracks(
    int playlistId,
    Iterable<Track> tracks,
  ) async {
    final existing = (await _repo.trackIds(playlistId)).toSet();
    var added = 0;
    var duplicate = 0;
    var failed = 0;
    for (final track in tracks) {
      final trackId = await _localTrackId(track);
      if (trackId == null) {
        failed++;
        continue;
      }
      if (existing.contains(trackId)) {
        duplicate++;
        continue;
      }
      await _repo.addTrack(playlistId, trackId);
      existing.add(trackId);
      added++;
    }
    _refresh(playlistId);
    return PlaylistAddResult(
      added: added,
      duplicate: duplicate,
      failed: failed,
    );
  }

  /// 从歌单移除曲目。
  ///
  /// 未入库的曲目（`id == null`）不可能在歌单里，直接返回，不为移除触发入库。
  Future<void> removeTrack(int playlistId, Track track) async {
    final trackId = track.id;
    if (trackId == null) return;
    await _repo.removeTrack(playlistId, trackId);
    _refresh(playlistId);
  }

  /// 调整曲目顺序：把 [fromIndex] 的条目移到 [toIndex]（移除后的最终下标）。
  Future<void> reorder(int playlistId, int fromIndex, int toIndex) async {
    await _repo.reorder(playlistId, fromIndex, toIndex);
    _refresh(playlistId);
  }

  /// 清空歌单内全部曲目。
  Future<void> clear(int playlistId) async {
    await _repo.clear(playlistId);
    _refresh(playlistId);
  }

  void _refresh(int playlistId) {
    _ref.invalidate(playlistTracksProvider(playlistId));
    // 曲目数随列表一起刷新（playlistTrackCountsProvider watch playlistsProvider）。
    _ref.invalidate(playlistsProvider);
  }
}

final playlistActionsProvider = Provider<PlaylistActions>(PlaylistActions.new);
