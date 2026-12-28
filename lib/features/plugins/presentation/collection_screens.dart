import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/paging/paged_controller.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/domain/collection_favorite.dart';
import '../../library/presentation/collection_favorite_button.dart';
import '../application/plugin_content_service.dart';
import '../compat/media_adapter.dart';
import '../domain/plugin_record.dart';
import 'plugin_providers.dart';
import 'track_list_view.dart';

/// 按插件 id 找出来源插件（已移除/停用时返回 null）。
PluginRecord? _pluginOf(WidgetRef ref, String? pluginId) {
  final repo = ref.watch(pluginRepositoryProvider).value;
  if (repo == null || pluginId == null) return null;
  return repo.plugins.where((p) => p.id == pluginId).firstOrNull;
}

/// 歌单详情。
class SheetScreen extends ConsumerWidget {
  const SheetScreen({super.key, required this.item});

  /// 由路由 extra 传入；缺失时按「内容不可用」处理。
  final MediaItem? item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = this.item;
    if (item == null) return const _Unavailable(title: '');
    final plugin = _pluginOf(ref, item.pluginId);
    if (plugin == null) return _Unavailable(title: item.title);
    final actions = ref.read(pluginContentServiceProvider);
    return Scaffold(
      appBar: AppBar(
        title: Text(item.title.isEmpty ? '歌单' : item.title),
        actions: [
          CollectionFavoriteButton(
            favorite: CollectionFavorite.fromMediaItem(
              kind: CollectionFavoriteKind.playlist,
              item: item,
            ),
          ),
        ],
      ),
      body: TrackListView(
        header: CollectionHeader(
          title: item.title.isEmpty ? '歌单' : item.title,
          subtitle: item.description,
          coverUrl: item.artwork,
        ),
        loader: (page) => actions.fetchSheetSongs(plugin, item, page: page),
      ),
    );
  }
}

/// 专辑详情。
class AlbumScreen extends ConsumerWidget {
  const AlbumScreen({super.key, required this.item});

  /// 由路由 extra 传入；缺失时按「内容不可用」处理。
  final MediaItem? item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = this.item;
    if (item == null) return const _Unavailable(title: '');
    final plugin = _pluginOf(ref, item.pluginId);
    if (plugin == null) return _Unavailable(title: item.title);
    final actions = ref.read(pluginContentServiceProvider);
    final album = item is AlbumItem ? item : null;
    final artistItem = album == null ? null : artistFromAlbum(album);
    return Scaffold(
      appBar: AppBar(
        title: Text(item.title.isEmpty ? '专辑' : item.title),
        actions: [
          CollectionFavoriteButton(
            favorite: CollectionFavorite.fromMediaItem(
              kind: CollectionFavoriteKind.album,
              item: item,
            ),
          ),
        ],
      ),
      body: TrackListView(
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CollectionHeader(
              title: item.title.isEmpty ? '专辑' : item.title,
              subtitle: item.description,
              coverUrl: item.artwork,
            ),
            if (artistItem != null)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: TextButton.icon(
                  onPressed: () => context.push('/artist', extra: artistItem),
                  icon: const Icon(Icons.person_rounded, size: 18),
                  label: Text(
                    artistItem.title.isEmpty ? '查看歌手' : artistItem.title,
                  ),
                ),
              ),
          ],
        ),
        loader: (page) => actions.fetchAlbumSongs(plugin, item, page: page),
      ),
    );
  }
}

/// 歌手页：单曲 + 专辑两个 Tab。
class ArtistScreen extends ConsumerWidget {
  const ArtistScreen({super.key, required this.item});

  /// 由路由 extra 传入；缺失时按「内容不可用」处理。
  final MediaItem? item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = this.item;
    if (item == null) return const _Unavailable(title: '');
    final plugin = _pluginOf(ref, item.pluginId);
    if (plugin == null) return _Unavailable(title: item.title);
    final actions = ref.read(pluginContentServiceProvider);
    final name = item.title.isEmpty ? '歌手' : item.title;
    return DefaultTabController(
      length: 2,
      child: Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(
            title: Text(name),
            actions: [
              CollectionFavoriteButton(
                favorite: CollectionFavorite.fromMediaItem(
                  kind: CollectionFavoriteKind.artist,
                  item: item,
                ),
              ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.page,
                  AppSpacing.xs,
                  AppSpacing.page,
                  AppSpacing.sm,
                ),
                child: Row(
                  children: [
                    ClipOval(
                      child: SizedBox(
                        width: 72,
                        height: 72,
                        child: item.artwork.isEmpty
                            ? _avatarPlaceholder(context)
                            : CoverImage(
                                url: item.artwork,
                                decodeWidth: 72,
                                icon: Icons.person_rounded,
                                iconSize: 30,
                              ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: AppText.detailTitle,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          if (item.description.isNotEmpty)
                            Text(
                              item.description,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppText.rowSubtitle,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const TabBar(
                tabs: [
                  Tab(text: '单曲'),
                  Tab(text: '专辑'),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    TrackListView(
                      emptyHint: '暂无单曲',
                      loader: (page) async {
                        final res = await actions.fetchArtistWorks(
                          plugin,
                          item,
                          page: page,
                        );
                        return (
                          data: res.data.whereType<Track>().toList(),
                          isEnd: res.isEnd,
                        );
                      },
                    ),
                    _ArtistAlbums(plugin: plugin, artist: item),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _avatarPlaceholder(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    child: Icon(
      Icons.person_rounded,
      size: 36,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}

/// 歌手页「专辑」Tab：分页加载专辑，点击进入专辑详情。
class _ArtistAlbums extends ConsumerStatefulWidget {
  const _ArtistAlbums({required this.plugin, required this.artist});

  final PluginRecord plugin;
  final MediaItem artist;

  @override
  ConsumerState<_ArtistAlbums> createState() => _ArtistAlbumsState();
}

class _ArtistAlbumsState extends ConsumerState<_ArtistAlbums> {
  late final PagedController<MediaItem> _paged;

  @override
  void initState() {
    super.initState();
    _paged = PagedController<MediaItem>(_loadPage);
    _paged.start();
  }

  @override
  void dispose() {
    _paged.dispose();
    super.dispose();
  }

  Future<({List<MediaItem> data, bool isEnd})> _loadPage(int page) async {
    final res = await ref
        .read(pluginContentServiceProvider)
        .fetchArtistWorks(
          widget.plugin,
          widget.artist,
          page: page,
          type: 'album',
        );
    return (data: res.data.whereType<MediaItem>().toList(), isEnd: res.isEnd);
  }

  @override
  Widget build(BuildContext context) {
    return PagedView<MediaItem>(
      controller: _paged,
      empty: const EmptyState(
        icon: Icons.album_rounded,
        title: '暂无专辑',
        message: '换个歌手试试。',
      ),
      builder: (context, state) => ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            GroupCard(
              dividerIndent: AppSpacing.dividerIndentTrack,
              children: [
                for (final album in state.items)
                  CollectionRow(
                    item: album,
                    fallbackTitle: '专辑',
                    placeholderIcon: Icons.album_rounded,
                    onTap: () => context.push('/album', extra: album),
                  ),
              ],
            ),
            PagedFooter<MediaItem>(controller: _paged, state: state),
          ],
        ),
      ),
    );
  }
}

/// 插件已被移除/停用时的占位页。
class _Unavailable extends StatelessWidget {
  const _Unavailable({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title.isEmpty ? '详情' : title)),
      body: const EmptyState(
        icon: Icons.extension_off_rounded,
        title: '插件不可用',
        message: '该内容来自的插件已被移除或停用。',
      ),
    );
  }
}
