import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../playback/data/library_store.dart';

/// 本地音乐库存储（启动时 open 后注入；未注入则懒加载）。
final libraryStoreProvider = FutureProvider<LibraryStore>((ref) {
  return LibraryStore.open();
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

/// 播放历史。
class HistoryNotifier extends AsyncNotifier<List<Track>> {
  @override
  Future<List<Track>> build() async {
    final store = await ref.watch(libraryStoreProvider.future);
    return store.loadHistory();
  }

  Future<void> record(Track item) async {
    final store = await ref.read(libraryStoreProvider.future);
    final list = await store.pushHistory(item);
    state = AsyncData(list);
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
  if (identity != null && identity.isNotEmpty) return identity;
  return '${track.pluginId ?? ''}:${track.id.isNotEmpty ? track.id : track.title}';
}
