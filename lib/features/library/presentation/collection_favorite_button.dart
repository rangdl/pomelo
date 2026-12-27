import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/top_toast.dart';
import '../domain/collection_favorite.dart';
import 'collection_favorite_providers.dart';

/// 集合条目（歌单 / 专辑 / 歌手）的收藏切换按钮。
///
/// 用于详情页 AppBar；收藏状态来自 [collectionFavoritesProvider]，
/// 与曲目收藏（`loved`）互不影响。
class CollectionFavoriteButton extends ConsumerWidget {
  const CollectionFavoriteButton({super.key, required this.favorite});

  final CollectionFavorite favorite;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favorites =
        ref.watch(collectionFavoritesProvider).value ??
        const <CollectionFavorite>[];
    final selected = favorites.any((f) => f.id == favorite.id);
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      key: ValueKey('collection-favorite-${favorite.id}'),
      tooltip: selected
          ? '取消收藏${favorite.kind.label}'
          : '收藏${favorite.kind.label}',
      icon: Icon(
        selected ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: selected ? scheme.primary : null,
      ),
      onPressed: () async {
        try {
          final nowFav = await ref
              .read(collectionFavoritesProvider.notifier)
              .toggle(favorite);
          if (!context.mounted) return;
          TopToast.success(nowFav ? '已收藏${favorite.kind.label}' : '已取消收藏');
        } catch (e) {
          if (!context.mounted) return;
          TopToast.error('收藏操作失败：$e');
        }
      },
    );
  }
}
