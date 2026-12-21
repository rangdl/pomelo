import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../filesource/data/file_scanner.dart';
import '../../filesource/data/file_source_repository.dart';
import '../../library/data/database.dart';
import '../../library/data/track_library_repository.dart';
import '../../playback/data/library_store.dart';

/// 本地数据库实例。启动时注入；未注入时自行打开（测试/懒加载路径）。
final libraryDatabaseProvider = Provider<LibraryDatabase>((ref) {
  throw UnimplementedError('libraryDatabaseProvider 需在启动时 override');
});

/// 本地媒体库仓库（启动时 open 后注入；未注入则懒加载）。
///
/// 懒加载路径仅供测试与「未跑迁移就用到」的场景；正常启动由 `main()`
/// 完成 open + 迁移后 override。
final trackLibraryRepositoryProvider = FutureProvider<TrackLibraryRepository>((
  ref,
) async {
  final db = ref.watch(libraryDatabaseProvider);
  return TrackLibraryRepository(db);
});

/// 本地音乐库存储门面。接口与旧 `LibraryStore` 一致，底层是 SQLite。
final libraryStoreProvider = FutureProvider<LibraryStore>((ref) async {
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return LibraryStore(repo);
});

/// 收藏列表。
class FavoritesNotifier extends AsyncNotifier<List<Track>> {
  @override
  Future<List<Track>> build() async {
    final store = await ref.watch(libraryStoreProvider.future);
    return store.loadFavorites();
  }

  Future<bool> toggle(Track item) async {
    final store = await ref.read(libraryStoreProvider.future);
    final nowFav = await store.toggleFavorite(item);
    state = AsyncData(await store.loadFavorites());
    return nowFav;
  }

  bool contains(Track item) {
    final list = state.value ?? const [];
    final key = _key(item);
    return list.any((e) => _key(e) == key);
  }

  Future<void> clear() async {
    final store = await ref.read(libraryStoreProvider.future);
    await store.clearFavorites();
    state = const AsyncData([]);
  }

  /// 批量收藏，返回新增数量（已收藏的不重复计入）。
  Future<int> addAll(Iterable<Track> items) async {
    final store = await ref.read(libraryStoreProvider.future);
    final before = (await store.loadFavorites()).length;
    final list = await store.addFavorites(items);
    state = AsyncData(list);
    return list.length - before;
  }
}

final favoritesProvider = AsyncNotifierProvider<FavoritesNotifier, List<Track>>(
  FavoritesNotifier.new,
);

/// 播放历史（分页，每页 30 条）。
class HistoryNotifier extends AsyncNotifier<List<Track>> {
  static const int pageSize = 30;

  int _loadedPages = 1;

  @override
  Future<List<Track>> build() async {
    final store = await ref.watch(libraryStoreProvider.future);
    _loadedPages = 1;
    return store.loadHistory(limit: pageSize, offset: 0);
  }

  /// 加载下一页；返回是否还有更多。
  Future<bool> loadMore() async {
    final current = state.value;
    if (current == null) return false;
    final store = await ref.read(libraryStoreProvider.future);
    final next = await store.loadHistory(
      limit: pageSize,
      offset: _loadedPages * pageSize,
    );
    if (next.isEmpty) return false;
    _loadedPages++;
    state = AsyncData([...current, ...next]);
    return next.length == pageSize;
  }

  Future<void> clear() async {
    final store = await ref.read(libraryStoreProvider.future);
    await store.clearHistory();
    state = const AsyncData([]);
  }
}

final historyProvider = AsyncNotifierProvider<HistoryNotifier, List<Track>>(
  HistoryNotifier.new,
);

String _key(Track track) {
  final identity = track.identity;
  if (identity.isNotEmpty) return identity;
  return '${track.pluginId ?? ''}:${track.id ?? track.title}';
}

/// 文件源配置仓库（宿主内置的 local / smb / webdav / nfs / sftp 文件源）。
final fileSourceRepositoryProvider = Provider<FileSourceRepository>((ref) {
  return FileSourceRepository(ref.watch(libraryDatabaseProvider));
});

/// 文件源列表（设置页展示用；增删改后 invalidate 刷新）。
final fileSourceListProvider = FutureProvider<List<FileSourceRow>>((ref) {
  return ref.watch(fileSourceRepositoryProvider).list();
});

/// 文件源扫描器（扫描时使用统一入库管线）。
final fileScannerProvider = FutureProvider<FileScanner>((ref) async {
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return FileScanner(
    db: ref.watch(libraryDatabaseProvider),
    repository: repo,
  );
});
