import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/track.dart';
import '../../../shared/paging/paged_controller.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../download/presentation/download_actions.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/playback_providers.dart';
import '../../playback/presentation/player_sheet.dart';
import 'track_more.dart';

/// 一页歌曲的加载器：返回本页数据与是否到底。
typedef TrackPageLoader = Future<({List<Track> data, bool isEnd})> Function(
  int page,
);

/// 歌单/专辑/歌手单曲共用的分页歌曲列表。
///
/// 只负责「翻页 + 播放」，头部信息由调用方以 [header] 传入。
/// 加载/失败/空态由共享的 [PagedView] 统一处理，本组件不再内置状态机。
class TrackListView extends ConsumerStatefulWidget {
  const TrackListView({
    super.key,
    required this.loader,
    this.header,
    this.emptyHint = '这里还没有歌曲',
    this.emptyMessage = '换个歌单或稍后重试。',
    this.resetKey,
    this.hasNavigation = false,
    this.playAllLoader,
  });

  final TrackPageLoader loader;
  final Widget? header;
  final String emptyHint;

  /// 空态下的补充说明。
  final String emptyMessage;

  /// 值变化时清空已加载数据并从第一页重来（如切换到另一个歌手）。
  final Object? resetKey;

  /// 一级页面（「我的」页 Tab）传 true：底部还要避开导航胶囊。
  final bool hasNavigation;

  /// 「播放全部 / 随机播放」的数据源；不传时播放已加载的条目。
  ///
  /// 分页列表默认只拿到前几页；本地库这类「全量都在库里」的场景，
  /// 播放全部要按当前条件取全部曲目。
  final Future<List<Track>> Function()? playAllLoader;

  @override
  ConsumerState<TrackListView> createState() => _TrackListViewState();
}

class _TrackListViewState extends ConsumerState<TrackListView> {
  late final PagedController<Track> _paged;

  @override
  void initState() {
    super.initState();
    // 用间接闭包读取 widget.loader，父组件换 loader 后新请求才会用新数据源。
    _paged = PagedController<Track>((page) => widget.loader(page));
    _paged.start();
  }

  @override
  void didUpdateWidget(TrackListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetKey != widget.resetKey) _paged.start();
  }

  @override
  void dispose() {
    _paged.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final playing = ref.watch(nowPlayingProvider);
    return PagedView<Track>(
      controller: _paged,
      empty: EmptyState(
        icon: Icons.music_note_rounded,
        title: widget.emptyHint,
        message: widget.emptyMessage,
      ),
      builder: (context, state) {
        final items = state.items;
        return ContentFrame(
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(
                context,
                ref,
                hasNavigation: widget.hasNavigation,
              ),
            ),
            children: [
              if (widget.header != null) widget.header!,
              Row(
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () => _playAll(items, shuffle: false),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: const Text('播放全部'),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  TextButton.icon(
                    onPressed: () => _playAll(items, shuffle: true),
                    icon: const Icon(Icons.shuffle_rounded, size: 18),
                    label: const Text('随机播放'),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  TextButton.icon(
                    onPressed: () => _downloadAll(items),
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: const Text('下载'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final (i, item) in items.indexed)
                    TrackTile(
                      item: item,
                      isPlaying: _isCurrent(item, playing),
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
              PagedFooter<Track>(controller: _paged, state: state),
            ],
          ),
        );
      },
    );
  }

  /// 批量下载：优先取全量曲目（[TrackListView.playAllLoader]），
  /// 没有时继续按 loader 翻页直到到底。
  Future<void> _downloadAll(List<Track> loaded) async {
    List<Track> items;
    try {
      final playAll = widget.playAllLoader;
      if (playAll != null) {
        items = await playAll();
      } else {
        items = <Track>[...loaded];
        final state = _paged.state.value;
        if (state != null && !state.end) {
          var page = state.page;
          // 最多再翻 50 页，防止异常 loader 死循环。
          for (var i = 0; i < 50; i++) {
            final res = await widget.loader(++page);
            items.addAll(res.data);
            if (res.isEnd || res.data.isEmpty) break;
          }
        }
      }
    } catch (e) {
      if (mounted) TopToast.error('获取曲目失败：$e');
      return;
    }
    if (items.isEmpty || !mounted) return;
    await showDownloadQualitySheet(context, ref, items);
  }

  /// 播放全部 / 随机播放；配了 [TrackListView.playAllLoader] 时先取全量曲目。
  Future<void> _playAll(List<Track> loaded, {required bool shuffle}) async {
    try {
      final loader = widget.playAllLoader;
      final items = loader == null ? loaded : await loader();
      if (items.isEmpty) return;
      final actions = ref.read(playerActionsProvider);
      if (shuffle) {
        await actions.shufflePlay(items);
      } else {
        await actions.playAll(items);
      }
    } catch (e) {
      if (mounted) TopToast.error('播放失败: $e');
    }
  }

  /// 判断列表项是否就是当前正在播放的曲目（插件 id + 曲目 id）。
  bool _isCurrent(Track item, Track? playing) {
    if (playing == null) return false;
    if ((item.pluginId ?? '') != (playing.pluginId ?? '')) return false;
    final a = item.identity.isNotEmpty ? item.identity : item.title;
    final b = playing.identity.isNotEmpty ? playing.identity : playing.title;
    return a.isNotEmpty && a == b;
  }
}

/// 详情页通用头部：大封面 + 标题 + 副标题。
class CollectionHeader extends StatelessWidget {
  const CollectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.coverUrl,
  });

  final String title;
  final String? subtitle;
  final String? coverUrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: AppRadius.cardBorder,
            child: SizedBox(
              width: 108,
              height: 108,
              child: CoverImage(
                url: coverUrl ?? '',
                decodeWidth: 108,
                icon: Icons.queue_music_rounded,
                iconSize: 40,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: AppText.detailTitle,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    subtitle!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
