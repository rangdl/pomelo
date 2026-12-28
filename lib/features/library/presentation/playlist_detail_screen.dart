import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/models/track.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../download/presentation/download_actions.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/playback_providers.dart';
import '../../playback/presentation/player_sheet.dart';
import '../../plugins/presentation/track_list_view.dart' show CollectionHeader;
import '../../plugins/presentation/track_more.dart';
import '../data/database.dart';
import '../domain/smart_playlist_rule.dart';
import '../domain/track_rating.dart';
import 'collection_favorite_actions.dart';
import 'collection_favorite_button.dart';
import 'playlist_picker.dart';
import 'playlist_providers.dart';
import 'smart_playlist_editor_screen.dart';
import 'track_rating_actions.dart';

/// 歌单详情：播放 / 移除曲目 / 拖动排序，以及重命名、清空、删除歌单。
class PlaylistDetailScreen extends ConsumerWidget {
  const PlaylistDetailScreen({super.key, required this.playlistId});

  /// 由路由 extra 传入的歌单 id；缺失时按「歌单不存在」处理。
  final int? playlistId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = playlistId;
    if (id == null) return _missing('歌单不存在');
    final playlists = ref.watch(playlistsProvider);
    final playlist = playlists.value?.where((p) => p.id == id).firstOrNull;
    if (playlist == null) {
      if (playlists.isLoading) {
        return _scaffold(
          title: '歌单',
          body: const Center(child: CircularProgressIndicator()),
        );
      }
      if (playlists.hasError) {
        return _scaffold(
          title: '歌单',
          body: EmptyState(
            icon: Icons.error_outline_rounded,
            title: '加载歌单失败',
            message: '${playlists.error}',
            actions: [
              FilledButton.tonalIcon(
                onPressed: () => ref.invalidate(playlistsProvider),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ],
          ),
        );
      }
      return _missing('歌单不存在');
    }
    return _scaffold(
      title: playlist.name.isEmpty ? '未命名歌单' : playlist.name,
      actions: [
        CollectionFavoriteButton(favorite: localPlaylistFavorite(playlist)),
        PopupMenuButton<String>(
          tooltip: '更多',
          icon: const Icon(Icons.more_vert_rounded),
          position: PopupMenuPosition.under,
          onSelected: (value) => _onMenu(context, ref, playlist, value),
          itemBuilder: (context) => [
            if (playlist.kind == 'smart')
              const PopupMenuItem(value: 'editRule', child: Text('编辑规则')),
            const PopupMenuItem(value: 'rename', child: Text('重命名')),
            if (playlist.kind != 'smart')
              const PopupMenuItem(value: 'clear', child: Text('清空曲目')),
            const PopupMenuItem(value: 'delete', child: Text('删除歌单')),
          ],
        ),
      ],
      body: _PlaylistTracks(playlist: playlist),
    );
  }

  Widget _missing(String title) => _scaffold(
    title: '歌单',
    body: EmptyState(
      icon: Icons.queue_music_rounded,
      title: title,
      message: '该歌单可能已被删除。',
    ),
  );

  Widget _scaffold({
    required String title,
    required Widget body,
    List<Widget> actions = const [],
  }) {
    return Scaffold(
      appBar: AppBar(title: Text(title), actions: actions),
      body: body,
    );
  }

  Future<void> _onMenu(
    BuildContext context,
    WidgetRef ref,
    PlaylistRow playlist,
    String value,
  ) async {
    // 先取好 notifier / actions：弹层或返回后 widget 可能已卸载，再读 ref 会抛。
    final playlists = ref.read(playlistsProvider.notifier);
    final actions = ref.read(playlistActionsProvider);
    switch (value) {
      case 'editRule':
        await context.push(
          '/smart-playlist-edit',
          extra: SmartPlaylistEditorArgs(
            playlistId: playlist.id,
            name: playlist.name,
            rule:
                SmartPlaylistRule.decode(playlist.rulesJson) ??
                const SmartPlaylistRule(),
          ),
        );
      case 'rename':
        final name = await showPlaylistNamePrompt(
          context,
          title: '重命名歌单',
          initial: playlist.name,
          confirmLabel: '保存',
        );
        if (name == null) return;
        try {
          await playlists.rename(playlist.id, name);
          TopToast.success('已重命名');
        } catch (e) {
          TopToast.error('重命名失败: $e');
        }
      case 'clear':
        final confirmed = await showAppConfirm(
          context: context,
          title: '清空歌单',
          message: '将移除「${playlist.name}」里的全部曲目，此操作无法撤销。',
          confirmLabel: '清空',
          danger: true,
        );
        if (!confirmed) return;
        try {
          await actions.clear(playlist.id);
          TopToast.success('已清空歌单');
        } catch (e) {
          TopToast.error('清空失败: $e');
        }
      case 'delete':
        final confirmed = await showAppConfirm(
          context: context,
          title: '删除歌单',
          message: '将删除歌单「${playlist.name}」，此操作无法撤销。',
          confirmLabel: '删除',
          danger: true,
        );
        if (!confirmed || !context.mounted) return;
        // 先返回再删：避免详情页在删除后闪一下「歌单不存在」。
        context.pop();
        try {
          await playlists.delete(playlist.id);
          TopToast.success('已删除歌单');
        } catch (e) {
          TopToast.error('删除失败: $e');
        }
    }
  }
}

/// 歌单曲目列表：播放全部 / 随机播放 / 逐首移除 / 拖动排序，
/// 以及按评分查看排序（不改变歌单内保存的顺序）。
class _PlaylistTracks extends ConsumerStatefulWidget {
  const _PlaylistTracks({required this.playlist});

  final PlaylistRow playlist;

  @override
  ConsumerState<_PlaylistTracks> createState() => _PlaylistTracksState();
}

class _PlaylistTracksState extends ConsumerState<_PlaylistTracks> {
  bool _sortByRating = false;

  PlaylistRow get playlist => widget.playlist;

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(playlistTracksProvider(playlist.id));
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载歌单曲目失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () =>
                ref.invalidate(playlistTracksProvider(playlist.id)),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (tracks) => _buildList(context, tracks),
    );
  }

  void _openEditor() {
    context.push(
      '/smart-playlist-edit',
      extra: SmartPlaylistEditorArgs(
        playlistId: playlist.id,
        name: playlist.name,
        rule:
            SmartPlaylistRule.decode(playlist.rulesJson) ??
            const SmartPlaylistRule(),
      ),
    );
  }

  Widget _buildList(BuildContext context, List<Track> tracks) {
    final playing = ref.watch(nowPlayingProvider);
    final scheme = Theme.of(context).colorScheme;
    final isSmart = playlist.kind == 'smart';
    final name = playlist.name.isEmpty ? '未命名歌单' : playlist.name;
    final rule = isSmart ? SmartPlaylistRule.decode(playlist.rulesJson) : null;
    final ratings = !isSmart && _sortByRating
        ? ref.watch(trackRatingsProvider).value ?? const <int, int>{}
        : const <int, int>{};
    final visibleTracks = !isSmart && _sortByRating
        ? sortTracksByRating(tracks, ratings)
        : tracks;
    final canReorder = !isSmart && !_sortByRating;
    return ContentFrame(
      child: ListView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.sm,
          AppSpacing.page,
          pageBottomPadding(context, ref),
        ),
        children: [
          CollectionHeader(
            title: name,
            subtitle: isSmart
                ? '智能歌单 · 共 ${tracks.length} 首'
                : '共 ${tracks.length} 首',
          ),
          if (isSmart)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                '规则：${rule?.summary ?? '未设置条件'}',
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          if (tracks.isEmpty)
            EmptyState(
              icon: isSmart
                  ? Icons.auto_awesome_rounded
                  : Icons.queue_music_rounded,
              title: isSmart ? '没有符合条件的曲目' : '歌单还是空的',
              message: isSmart
                  ? '当前规则：${rule?.summary ?? '未设置条件'}。可编辑规则调整条件，或先收藏/播放一些本地音乐。'
                  : '在歌曲长按菜单里选择「加入歌单」，或在播放队列里「存为歌单」。',
              actions: isSmart
                  ? [
                      FilledButton.tonalIcon(
                        onPressed: _openEditor,
                        icon: const Icon(Icons.tune_rounded, size: 18),
                        label: const Text('编辑规则'),
                      ),
                    ]
                  : const [],
            )
          else ...[
            Row(
              children: [
                FilledButton.tonalIcon(
                  onPressed: () =>
                      ref.read(playerActionsProvider).playAll(visibleTracks),
                  icon: const Icon(Icons.play_arrow_rounded, size: 20),
                  label: const Text('播放全部'),
                ),
                const SizedBox(width: AppSpacing.sm),
                TextButton.icon(
                  onPressed: () => ref
                      .read(playerActionsProvider)
                      .shufflePlay(visibleTracks),
                  icon: const Icon(Icons.shuffle_rounded, size: 18),
                  label: const Text('随机播放'),
                ),
                const SizedBox(width: AppSpacing.sm),
                TextButton.icon(
                  onPressed: () =>
                      showDownloadQualitySheet(context, ref, visibleTracks),
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: const Text('下载'),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            if (!isSmart) ...[
              Row(
                children: [
                  Text(
                    '排序',
                    style: TextStyle(
                      fontSize: AppText.compact,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  TextFilterButton(
                    key: const ValueKey('playlist-sort-manual'),
                    label: '歌单顺序',
                    selected: !_sortByRating,
                    onTap: () => setState(() => _sortByRating = false),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  TextFilterButton(
                    key: const ValueKey('playlist-sort-rating'),
                    label: '按评分',
                    selected: _sortByRating,
                    onTap: () => setState(() => _sortByRating = true),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
            ],
            Material(
              color:
                  Theme.of(context).cardTheme.color ??
                  scheme.surfaceContainerHigh,
              borderRadius: AppRadius.cardBorder,
              clipBehavior: Clip.antiAlias,
              child: canReorder
                  ? ReorderableListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: visibleTracks.length,
                      // onReorderItem 的 to 已是移除后的最终下标，与仓库层语义一致。
                      onReorderItem: (from, to) => ref
                          .read(playlistActionsProvider)
                          .reorder(playlist.id, from, to),
                      itemBuilder: (context, index) => _buildTile(
                        context,
                        item: visibleTracks[index],
                        index: index,
                        playList: visibleTracks,
                        playing: playing,
                        dragIndex: index,
                      ),
                    )
                  : Column(
                      children: [
                        for (final (index, item) in visibleTracks.indexed)
                          _buildTile(
                            context,
                            item: item,
                            index: index,
                            playList: visibleTracks,
                            playing: playing,
                            dragIndex: null,
                          ),
                      ],
                    ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTile(
    BuildContext context, {
    required Track item,
    required int index,
    required List<Track> playList,
    required Track? playing,
    required int? dragIndex,
  }) {
    return TrackTile(
      key: ValueKey(item.id ?? item.identity),
      item: item,
      isPlaying: _isCurrent(item, playing),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (playlist.kind != 'smart')
            IconButton(
              tooltip: '从歌单移除',
              icon: const Icon(Icons.remove_circle_outline_rounded, size: 20),
              onPressed: () => _remove(ref, item),
            ),
          if (dragIndex != null)
            // 桌面端用鼠标也能直接拖动排序。
            ReorderableDragStartListener(
              index: dragIndex,
              child: const Padding(
                padding: EdgeInsets.only(left: AppSpacing.sm),
                child: Icon(Icons.drag_handle_rounded, size: 20),
              ),
            ),
        ],
      ),
      onSecondaryTap: (details) => showTrackContextMenu(
        context,
        ref,
        item,
        position: details.globalPosition,
      ),
      onLongPress: () => showTrackContextMenu(context, ref, item),
      onTap: () async {
        try {
          await ref.read(playerActionsProvider).playFromList(playList, index);
          if (context.mounted && ref.read(openPlayerOnPlayProvider)) {
            showPlayerSheet(context);
          }
        } catch (e) {
          if (context.mounted) {
            TopToast.error('播放失败: $e');
          }
        }
      },
    );
  }

  Future<void> _remove(WidgetRef ref, Track item) async {
    try {
      await ref.read(playlistActionsProvider).removeTrack(playlist.id, item);
      TopToast.success('已从歌单移除');
    } catch (e) {
      TopToast.error('移除失败: $e');
    }
  }

  /// 判断列表项是否就是当前正在播放的曲目（与 TrackListView 同规则）。
  bool _isCurrent(Track item, Track? playing) {
    if (playing == null) return false;
    if ((item.pluginId ?? '') != (playing.pluginId ?? '')) return false;
    final a = item.identity.isNotEmpty ? item.identity : item.title;
    final b = playing.identity.isNotEmpty ? playing.identity : playing.title;
    return a.isNotEmpty && a == b;
  }
}
