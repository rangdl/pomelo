import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/domain/collection_favorite.dart';
import '../../library/presentation/collection_favorite_actions.dart';
import '../../library/presentation/collection_favorite_providers.dart';
import '../../library/presentation/local_library_view.dart';
import '../../library/presentation/playlists_screen.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/player_sheet.dart';
import 'library_providers.dart';
import 'track_more.dart';
import '../../../shared/settings/open_player_on_play.dart';

/// 我的：收藏、最近播放、歌单与本地音乐。
///
/// 外壳 [AdaptiveAppShell] 已提供 AppBar（标题「我的」），此页不再自套
/// Scaffold 的 AppBar，只放 TabBar + 内容。
class LibraryScreen extends ConsumerWidget {
  const LibraryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return DefaultTabController(
      length: 4,
      // Builder 提供 DefaultTabController 之下的 context，
      // 否则在 build 里直接 DefaultTabController.of(context) 会找不到控制器。
      child: Builder(
        builder: (context) => Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: TabBar(
                    tabs: [
                      Tab(text: '收藏'),
                      Tab(text: '最近播放'),
                      Tab(text: '歌单'),
                      Tab(text: '本地'),
                    ],
                  ),
                ),
                // 「清空」只对收藏 / 历史两个 tab 有意义:收藏页清收藏,历史页清历史。
                // 收进更多菜单并二次确认,避免误触清空全部数据。
                // 歌单 / 本地 tab 自己提供入口,不显示清空菜单。
                AnimatedBuilder(
                  animation: DefaultTabController.of(context),
                  builder: (context, _) {
                    final index = DefaultTabController.of(context).index;
                    if (index >= 2) return const SizedBox.shrink();
                    final onHistory = index == 1;
                    return Padding(
                      padding: const EdgeInsets.only(right: AppSpacing.sm),
                      child: PopupMenuButton<String>(
                        tooltip: '更多',
                        icon: const Icon(Icons.more_horiz_rounded),
                        position: PopupMenuPosition.under,
                        onSelected: (_) async {
                          final confirmed = await showAppConfirm(
                            context: context,
                            title: onHistory ? '清空播放历史' : '清空收藏',
                            message: onHistory
                                ? '将移除全部播放记录，此操作无法撤销。'
                                : '将移除全部收藏（曲目、歌单、专辑、歌手），此操作无法撤销。',
                            confirmLabel: '清空',
                            danger: true,
                          );
                          if (!confirmed) return;
                          if (onHistory) {
                            await ref.read(historyProvider.notifier).clear();
                          } else {
                            await Future.wait([
                              ref.read(favoritesProvider.notifier).clear(),
                              ref
                                  .read(collectionFavoritesProvider.notifier)
                                  .clear(),
                            ]);
                          }
                          if (context.mounted) {
                            TopToast.success(onHistory ? '已清空播放历史' : '已清空收藏');
                          }
                        },
                        itemBuilder: (context) => [
                          PopupMenuItem(
                            value: 'clear',
                            child: Text(onHistory ? '清空播放历史' : '清空收藏'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
            const Expanded(
              child: TabBarView(
                children: [
                  _FavoritesTab(),
                  _SongList(tab: _ListTab.history),
                  PlaylistsView(hasNavigation: true),
                  LocalLibraryView(hasNavigation: true),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _ListTab { favorites, history }

/// 收藏 Tab 的子分类：曲目 / 歌单 / 专辑 / 歌手。
enum _FavoriteSubTab {
  tracks('曲目'),
  playlists('歌单'),
  albums('专辑'),
  artists('歌手');

  const _FavoriteSubTab(this.label);

  final String label;

  CollectionFavoriteKind? get collectionKind => switch (this) {
    _FavoriteSubTab.playlists => CollectionFavoriteKind.playlist,
    _FavoriteSubTab.albums => CollectionFavoriteKind.album,
    _FavoriteSubTab.artists => CollectionFavoriteKind.artist,
    _FavoriteSubTab.tracks => null,
  };
}

class _FavoritesTab extends StatefulWidget {
  const _FavoritesTab();

  @override
  State<_FavoritesTab> createState() => _FavoritesTabState();
}

class _FavoritesTabState extends State<_FavoritesTab> {
  _FavoriteSubTab _sub = _FavoriteSubTab.tracks;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.xs,
            AppSpacing.page,
            0,
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final tab in _FavoriteSubTab.values)
                  Padding(
                    padding: const EdgeInsets.only(right: AppSpacing.xs),
                    child: TextFilterButton(
                      key: ValueKey('favorite-tab-${tab.name}'),
                      label: tab.label,
                      selected: _sub == tab,
                      onTap: () => setState(() => _sub = tab),
                    ),
                  ),
              ],
            ),
          ),
        ),
        Expanded(
          child: switch (_sub) {
            _FavoriteSubTab.tracks => const _SongList(tab: _ListTab.favorites),
            _FavoriteSubTab.playlists => const _CollectionFavoritesList(
              kind: CollectionFavoriteKind.playlist,
            ),
            _FavoriteSubTab.albums => const _CollectionFavoritesList(
              kind: CollectionFavoriteKind.album,
            ),
            _FavoriteSubTab.artists => const _CollectionFavoritesList(
              kind: CollectionFavoriteKind.artist,
            ),
          },
        ),
      ],
    );
  }
}

/// 收藏 Tab 里的歌单 / 专辑 / 歌手列表。
class _CollectionFavoritesList extends ConsumerWidget {
  const _CollectionFavoritesList({required this.kind});

  final CollectionFavoriteKind kind;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(collectionFavoritesProvider);
    final scheme = Theme.of(context).colorScheme;
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载收藏失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () => ref.invalidate(collectionFavoritesProvider),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (all) {
        final items = [
          for (final favorite in all)
            if (favorite.kind == kind) favorite,
        ];
        if (items.isEmpty) {
          return EmptyState(
            icon: _collectionFavoriteIcon(kind),
            title: '还没有收藏${kind.label}',
            message: '在${kind.label}页点右上角 ♥ 收藏喜欢的${kind.label}。',
          );
        }
        return ContentFrame(
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref, hasNavigation: true),
            ),
            children: [
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final favorite in items)
                    ListTile(
                      leading: ClipRRect(
                        borderRadius: AppRadius.badgeBorder,
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: CoverImage(
                            url: favorite.cover,
                            decodeWidth: 40,
                            icon: _collectionFavoriteIcon(kind),
                            iconSize: 20,
                          ),
                        ),
                      ),
                      title: Text(
                        favorite.title.isEmpty
                            ? '未命名${kind.label}'
                            : favorite.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppText.rowTitle,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        favorite.subtitle.isEmpty
                            ? kind.label
                            : '${kind.label} · ${favorite.subtitle}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppText.rowSubtitle,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      trailing: IconButton(
                        tooltip: '取消收藏',
                        icon: Icon(
                          Icons.favorite_rounded,
                          size: 20,
                          color: scheme.primary,
                        ),
                        onPressed: () async {
                          try {
                            await ref
                                .read(collectionFavoritesProvider.notifier)
                                .remove(favorite.id);
                            if (!context.mounted) return;
                            TopToast.success('已取消收藏');
                          } catch (e) {
                            if (!context.mounted) return;
                            TopToast.error('取消收藏失败：$e');
                          }
                        },
                      ),
                      onTap: () => openCollectionFavorite(context, favorite),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

IconData _collectionFavoriteIcon(CollectionFavoriteKind kind) => switch (kind) {
  CollectionFavoriteKind.playlist => Icons.queue_music_rounded,
  CollectionFavoriteKind.album => Icons.album_rounded,
  CollectionFavoriteKind.artist => Icons.person_rounded,
};

class _SongList extends ConsumerWidget {
  const _SongList({required this.tab});

  final _ListTab tab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = tab == _ListTab.favorites
        ? ref.watch(favoritesProvider)
        : ref.watch(historyProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () {
              if (tab == _ListTab.favorites) {
                ref.invalidate(favoritesProvider);
              } else {
                ref.invalidate(historyProvider);
              }
            },
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (items) {
        if (items.isEmpty) {
          return EmptyState(
            icon: tab == _ListTab.favorites
                ? Icons.favorite_border_rounded
                : Icons.history_rounded,
            title: tab == _ListTab.favorites ? '还没有收藏' : '还没有播放记录',
            message: tab == _ListTab.favorites
                ? '在播放页点 ♥ 收藏喜欢的歌。'
                : '播放过的歌曲会出现在这里。',
          );
        }
        return ContentFrame(
          child: ListView(
            // 一级页面：底部同时有播放胶囊与导航胶囊。
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref, hasNavigation: true),
            ),
            children: [
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final (i, item) in items.indexed)
                    TrackTile(
                      item: item,
                      trailing: TrackMoreButton(item: item),
                      onSecondaryTap: (details) => showTrackContextMenu(
                        context,
                        ref,
                        item,
                        position: details.globalPosition,
                      ),
                      onLongPress: () =>
                          showTrackContextMenu(context, ref, item),
                      onTap: () async {
                        try {
                          await ref
                              .read(playerActionsProvider)
                              .playFromList(items, i);
                          if (context.mounted &&
                              ref.read(openPlayerOnPlayProvider)) {
                            showPlayerSheet(context);
                          }
                        } catch (e) {
                          if (context.mounted) {
                            TopToast.error('播放失败: $e');
                          }
                        }
                      },
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
