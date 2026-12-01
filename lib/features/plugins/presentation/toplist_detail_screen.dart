import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/open_player_on_play.dart';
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
  final List<Track> _songs = [];
  int _page = 0;
  bool _loading = false;
  bool _end = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_loading || _end) return;
    final item = widget.item;
    if (item == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final rt = await ref.read(pluginRuntimeProvider(widget.pluginId).future);
      final page = await rt.getTopListDetailPage(item, page: _page + 1);
      if (!mounted) return;
      setState(() {
        _page += 1;
        _songs.addAll(page.data);
        _end = page.isEnd || page.data.isEmpty;
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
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
      body: _buildBody(item, title),
    );
  }

  Widget _buildBody(MediaItem item, String title) {
    if (_songs.isEmpty && _loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_songs.isEmpty && _error != null) {
      return EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载榜单歌曲失败',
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
    if (_songs.isEmpty) {
      return const EmptyState(
        icon: Icons.queue_music_rounded,
        title: '该榜单暂无歌曲',
        message: '换个榜单或稍后再试。',
      );
    }
    return CenteredMaxWidth(
      child: ListView(
        padding: AppSpacing.pagePadding,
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
                    ref.read(playerActionsProvider).playAll(_songs),
                icon: const Icon(Icons.play_arrow_rounded, size: 20),
                label: const Text('播放全部'),
              ),
              const SizedBox(width: AppSpacing.sm),
              TextButton.icon(
                onPressed: () =>
                    ref.read(playerActionsProvider).shufflePlay(_songs),
                icon: const Icon(Icons.shuffle_rounded, size: 18),
                label: const Text('随机播放'),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          GroupCard(
            dividerIndent: AppSpacing.dividerIndentTrack,
            children: [
              for (final (i, item) in _songs.indexed)
                TrackTile(
                  item: item,
                  trailing: TrackMoreButton(item: item),
                  onTap: () => _play(i),
                ),
            ],
          ),
          if (!_end)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                child: TextButton(
                  onPressed: _loading ? null : _load,
                  child: _loading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('加载更多'),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _play(int index) async {
    try {
      await ref.read(playerActionsProvider).playFromList(_songs, index);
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
