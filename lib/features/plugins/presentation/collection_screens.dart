import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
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
    final actions = ref.read(playerActionsProvider);
    return Scaffold(
      appBar: AppBar(title: Text(item.title.isEmpty ? '歌单' : item.title)),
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
    final actions = ref.read(playerActionsProvider);
    final album = item is AlbumItem ? item : null;
    final artistItem = album == null ? null : artistFromAlbum(album);
    return Scaffold(
      appBar: AppBar(title: Text(item.title.isEmpty ? '专辑' : item.title)),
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
                  onPressed: () =>
                      context.push('/artist', extra: artistItem),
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
    final actions = ref.read(playerActionsProvider);
    final name = item.title.isEmpty ? '歌手' : item.title;
    return DefaultTabController(
      length: 2,
      child: Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(title: Text(name)),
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
  final List<MediaItem> _items = [];
  int _page = 0;
  bool _end = false;
  bool _loading = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_loading || _end) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await ref
          .read(playerActionsProvider)
          .fetchArtistWorks(
            widget.plugin,
            widget.artist,
            page: _page + 1,
            type: 'album',
          );
      if (!mounted) return;
      setState(() {
        _page += 1;
        _items.addAll(res.data.whereType<MediaItem>());
        _end = res.isEnd || res.data.isEmpty;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_items.isEmpty && _loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_items.isEmpty && _error != null) {
      return EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载失败',
        message: '$_error',
        actions: [
          FilledButton.tonalIcon(
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      );
    }
    if (_items.isEmpty) {
      return const EmptyState(
        icon: Icons.album_rounded,
        title: '暂无专辑',
        message: '换个歌手试试。',
      );
    }
    return CenteredMaxWidth(
      child: ListView(
        padding: AppSpacing.pagePadding,
        children: [
          GroupCard(
            dividerIndent: AppSpacing.dividerIndentTrack,
            children: [
              for (final album in _items)
                CollectionRow(
                  item: album,
                  fallbackTitle: '专辑',
                  placeholderIcon: Icons.album_rounded,
                  onTap: () => context.push('/album', extra: album),
                ),
            ],
          ),
          if (!_end)
            Center(
              child: TextButton(
                onPressed: _loading ? null : _load,
                child: const Text('加载更多'),
              ),
            ),
        ],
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
