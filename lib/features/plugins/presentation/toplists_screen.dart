import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/player_sheet.dart';
import '../domain/plugin_record.dart';
import 'plugin_providers.dart';
import 'track_more.dart';
import 'toplists_providers.dart';
import '../../../shared/settings/open_player_on_play.dart';

/// 榜单页：按榜单分组展示，点榜单看歌曲，点歌播放。
///
/// [initialItem] 非空时(如从搜索发现区点榜单封面跳入)直接进入该榜单的歌曲列表。
class TopListsScreen extends ConsumerStatefulWidget {
  const TopListsScreen({super.key, this.initialItem});

  /// 进入页面即打开的榜单项。
  final MediaItem? initialItem;

  @override
  ConsumerState<TopListsScreen> createState() => _TopListsScreenState();
}

class _TopListsScreenState extends ConsumerState<TopListsScreen> {
  /// 当前选中的榜单（null 表示还在榜单目录页）。
  MediaItem? _selected;
  List<Track>? _songs;
  bool _loadingSongs = false;
  Object? _songsError;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialItem;
    if (initial != null) {
      _selected = initial;
      _loadingSongs = true;
      // 等首帧后再读 provider 并拉取歌曲,避免 build 期间改状态。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final plugin = ref.read(toplistPluginProvider);
        if (plugin == null) {
          // 没有可用插件时不能一直停在加载中。
          setState(() {
            _loadingSongs = false;
            _selected = null;
          });
          return;
        }
        _openList(plugin, initial);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final plugin = ref.watch(toplistPluginProvider);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _selected == null
              ? '榜单'
              : (_selected!.title.isEmpty ? '榜单' : _selected!.title),
        ),
        leading: _selected == null
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => setState(() {
                  _selected = null;
                  _songs = null;
                }),
              ),
      ),
      body: plugin == null
          ? const EmptyState(
              icon: Icons.leaderboard_rounded,
              title: '没有支持榜单的插件',
              message: '安装一个支持榜单的插件后即可浏览榜单。',
            )
          : (_selected == null ? _buildCatalog(plugin) : _buildSongs(plugin)),
    );
  }

  Widget _buildCatalog(PluginRecord plugin) {
    final lists = ref.watch(topListsProvider(plugin.id));
    return lists.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载榜单失败',
        message: '$e',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () => ref.invalidate(topListsProvider(plugin.id)),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
      data: (groups) {
        final sections = <Widget>[];
        for (final group in groups) {
          final items = group.items;
          if (items.isEmpty) continue;
          final title = group.title.trim();
          if (title.isNotEmpty) {
            sections.add(
              Padding(
                padding: const EdgeInsets.only(
                  left: AppSpacing.xs,
                  top: AppSpacing.sm,
                  bottom: AppSpacing.xs,
                ),
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: AppText.rowSubtitle,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            );
          }
          sections.add(
            GroupCard(
              children: [
                for (final item in items)
                  SettingsItem(
                    icon: Icons.trending_up_rounded,
                    title: item.title.isEmpty ? '榜单' : item.title,
                    subtitle: item.description.isEmpty
                        ? null
                        : item.description,
                    onTap: () => _openList(plugin, item),
                  ),
              ],
            ),
          );
        }
        if (sections.isEmpty) {
          return const EmptyState(
            icon: Icons.leaderboard_rounded,
            title: '暂无榜单',
            message: '插件未返回榜单数据。',
          );
        }
        return CenteredMaxWidth(
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref),
            ),
            children: sections,
          ),
        );
      },
    );
  }

  Widget _buildSongs(PluginRecord plugin) {
    if (_loadingSongs) {
      return const Center(child: CircularProgressIndicator());
    }
    final songs = _songs ?? const [];
    if (_songsError != null) {
      return EmptyState(
        icon: Icons.error_outline_rounded,
        title: '加载榜单歌曲失败',
        message: '$_songsError',
        actions: [
          FilledButton.tonalIcon(
            onPressed: () {
              final selected = _selected;
              if (selected != null) _openList(plugin, selected);
            },
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      );
    }
    if (songs.isEmpty) {
      return const EmptyState(
        icon: Icons.queue_music_rounded,
        title: '该榜单暂无歌曲',
        message: '换个榜单或稍后再试。',
      );
    }
    return CenteredMaxWidth(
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
              for (final (i, item) in songs.indexed)
                TrackTile(
                  item: item,
                  trailing: TrackMoreButton(item: item),
                  onTap: () => _play(songs, i),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _openList(PluginRecord plugin, MediaItem item) async {
    setState(() {
      _selected = item;
      _loadingSongs = true;
      _songs = null;
      _songsError = null;
    });
    try {
      final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
      final songs = await rt.getTopListDetail(item);
      if (!mounted) return;
      setState(() {
        _songs = songs;
        _loadingSongs = false;
      });
    } catch (e) {
      // 失败时保留错误态与重试入口，不要伪装成「榜单没有歌」。
      if (!mounted) return;
      setState(() {
        _loadingSongs = false;
        _songs = null;
        _songsError = e;
      });
    }
  }

  Future<void> _play(List<Track> songs, int index) async {
    try {
      await ref.read(playerActionsProvider).playFromList(songs, index);
      if (mounted && ref.read(openPlayerOnPlayProvider)) {
        showPlayerSheet(context);
      }
    } catch (e) {
      if (mounted) {
        TopToast.error('播放失败: $e');
      }
    }
  }
}
