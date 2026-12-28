import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugins/presentation/library_providers.dart';
import '../data/collection_favorite_repository.dart';
import '../domain/collection_favorite.dart';

/// 集合条目收藏仓库（drift `collection_favorites` 表）。
final collectionFavoriteRepositoryProvider =
    Provider<CollectionFavoriteRepository>(
      (ref) => CollectionFavoriteRepository(ref.watch(libraryDatabaseProvider)),
    );

/// 集合条目收藏列表（歌单 / 专辑 / 歌手，按收藏时间倒序）。
class CollectionFavoritesNotifier
    extends AsyncNotifier<List<CollectionFavorite>> {
  CollectionFavoriteRepository get _repo =>
      ref.read(collectionFavoriteRepositoryProvider);

  @override
  Future<List<CollectionFavorite>> build() {
    return ref.watch(collectionFavoriteRepositoryProvider).list();
  }

  Future<void> _reload() async {
    state = AsyncData(await _repo.list());
  }

  /// 切换收藏状态：返回切换后是否已收藏。
  Future<bool> toggle(CollectionFavorite favorite) async {
    final nowFav = await _repo.toggle(favorite);
    await _reload();
    return nowFav;
  }

  /// 取消收藏指定条目。
  Future<void> remove(String id) async {
    await _repo.remove(id);
    await _reload();
  }

  /// 清空某一类条目收藏。
  Future<void> clearKind(CollectionFavoriteKind kind) async {
    await _repo.clearKind(kind);
    await _reload();
  }

  /// 清空全部条目收藏。
  Future<void> clear() async {
    await _repo.clear();
    state = const AsyncData([]);
  }
}

final collectionFavoritesProvider =
    AsyncNotifierProvider<
      CollectionFavoritesNotifier,
      List<CollectionFavorite>
    >(CollectionFavoritesNotifier.new);
