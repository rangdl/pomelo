import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/database.dart';
import 'playlist_picker.dart';
import 'playlist_providers.dart';
import 'smart_playlist_editor_screen.dart';

/// 歌单列表页（二级页面，路由 `/playlists`）。
///
/// 「我的」页的「歌单」Tab 复用同一个 [PlaylistsView]，区别只在底部留白：
/// 一级页面要同时避开导航胶囊与播放胶囊。
class PlaylistsScreen extends StatelessWidget {
  const PlaylistsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('歌单')),
      body: const PlaylistsView(),
    );
  }
}

/// 歌单列表主体：新建入口 + 歌单分组卡。
class PlaylistsView extends ConsumerWidget {
  const PlaylistsView({super.key, this.hasNavigation = false});

  /// 一级页面（「我的」页 Tab）传 true：底部还要避开导航胶囊。
  final bool hasNavigation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(playlistsProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载歌单失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () => ref.invalidate(playlistsProvider),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (playlists) {
        final counts =
            ref.watch(playlistTrackCountsProvider).value ?? const <int, int>{};
        return ContentFrame(
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref, hasNavigation: hasNavigation),
            ),
            children: [
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    key: const ValueKey('new-playlist-button'),
                    onPressed: () => createPlaylistFlow(context, ref),
                    icon: const Icon(Icons.add_rounded, size: 20),
                    label: const Text('新建歌单'),
                  ),
                  TextButton.icon(
                    key: const ValueKey('new-smart-playlist-button'),
                    onPressed: () => context.push(
                      '/smart-playlist-edit',
                      extra: const SmartPlaylistEditorArgs(),
                    ),
                    icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                    label: const Text('新建智能歌单'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              if (playlists.isEmpty)
                const EmptyState(
                  icon: Icons.queue_music_rounded,
                  title: '还没有歌单',
                  message:
                      '点「新建歌单」创建一个，或用「新建智能歌单」按条件自动选曲；'
                      '在歌曲菜单里也可以「加入歌单」。',
                )
              else
                GroupCard(
                  dividerIndent: AppSpacing.dividerIndentSettings,
                  children: [
                    for (final playlist in playlists)
                      _PlaylistRow(
                        playlist: playlist,
                        trackCount: counts[playlist.id] ?? 0,
                        onTap: () => context.push(
                          '/playlist-detail',
                          extra: playlist.id,
                        ),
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

class _PlaylistRow extends StatelessWidget {
  const _PlaylistRow({
    required this.playlist,
    required this.trackCount,
    required this.onTap,
  });

  final PlaylistRow playlist;
  final int trackCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isSmart = playlist.kind == 'smart';
    return ListTile(
      leading: Container(
        width: AppIconBadge.size,
        height: AppIconBadge.size,
        decoration: BoxDecoration(
          color: AppIconBadge.background(scheme),
          borderRadius: AppRadius.badgeBorder,
        ),
        child: Icon(
          isSmart ? Icons.auto_awesome_rounded : Icons.queue_music_rounded,
          size: AppIconBadge.glyphSize,
          color: AppIconBadge.foreground(scheme),
        ),
      ),
      title: Text(
        playlist.name.isEmpty ? '未命名歌单' : playlist.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          fontSize: AppText.rowTitle,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(
        isSmart ? '智能歌单 · $trackCount 首' : '$trackCount 首',
        style: TextStyle(
          fontSize: AppText.rowSubtitle,
          color: scheme.onSurfaceVariant,
        ),
      ),
      trailing: Icon(
        Icons.chevron_right_rounded,
        color: scheme.onSurfaceVariant,
      ),
      onTap: onTap,
    );
  }
}
