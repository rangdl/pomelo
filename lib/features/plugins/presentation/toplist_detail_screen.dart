import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/paging/paged_controller.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/player_sheet.dart';
import 'track_more.dart';
import 'track_list_view.dart';
import 'plugin_providers.dart';

/// 单个榜单的歌曲页（独立路由）。
///
/// 与 [TopListsScreen] 的区别：这里只有「这个榜单的歌曲」，不再在页面内部
/// 切换目录/歌曲两种状态。因此从首页点某个榜单进来后，返回键直接回到首页，
/// 而不是退回榜单目录页。
class TopListDetailScreen extends ConsumerStatefulWidget {
  const TopListDetailScreen({
    super.key,
    required this.pluginId,
    required this.item,
  });

  final String pluginId;

  /// 由路由 extra 传入；缺失时按「内容不可用」处理。
  final MediaItem? item;

  @override
  ConsumerState<TopListDetailScreen> createState() =>
      _TopListDetailScreenState();
}

class _TopListDetailScreenState extends ConsumerState<TopListDetailScreen> {
  late final PagedController<Track> _paged;

  @override
  void initState() {
    super.initState();
    _paged = PagedController<Track>(_loadPage);
    if (widget.item != null) _paged.start();
  }

  @override
  void dispose() {
    _paged.dispose();
    super.dispose();
  }

  Future<({List<Track> data, bool isEnd})> _loadPage(int page) async {
    final rt = await ref.read(pluginRuntimeProvider(widget.pluginId).future);
    return rt.getTopListDetailPage(widget.item!, page: page);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    if (item == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('榜单')),
        body: const EmptyState(
          icon: Icons.extension_off_rounded,
          title: '内容不可用',
          message: '缺少榜单信息，请返回重新进入。',
        ),
      );
    }
    final title = item.title.isEmpty ? '榜单' : item.title;
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: PagedView<Track>(
        controller: _paged,
        errorTitle: '加载榜单歌曲失败',
        empty: const EmptyState(
          icon: Icons.queue_music_rounded,
          title: '该榜单暂无歌曲',
          message: '换个榜单或稍后再试。',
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
              CollectionHeader(
                title: title,
                subtitle: item.description.isEmpty ? null : item.description,
                coverUrl: item.artwork,
              ),
              Row(
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        ref.read(playerActionsProvider).playAll(state.items),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: const Text('播放全部'),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  TextButton.icon(
                    onPressed: () => ref
                        .read(playerActionsProvider)
                        .shufflePlay(state.items),
                    icon: const Icon(Icons.shuffle_rounded, size: 18),
                    label: const Text('随机播放'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final (i, track) in state.items.indexed)
                    TrackTile(
                      item: track,
                      trailing: TrackMoreButton(item: track),
                      onTap: () => _play(i),
                    ),
                ],
              ),
              PagedFooter<Track>(controller: _paged, state: state),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _play(int index) async {
    try {
      await ref
          .read(playerActionsProvider)
          .playFromList(_paged.state.value?.items ?? const [], index);
      if (mounted && ref.read(openPlayerOnPlayProvider)) {
        showPlayerSheet(context);
      }
    } catch (e) {
      if (mounted) TopToast.error('播放失败: $e');
    }
  }
}

/// 从首页/榜单页跳转到单个榜单的歌曲页。
Future<void> pushTopListDetail(
  BuildContext context, {
  required String pluginId,
  required MediaItem item,
}) {
  return context.push(
    '/toplist-detail',
    extra: {'pluginId': pluginId, 'item': item},
  );
}
