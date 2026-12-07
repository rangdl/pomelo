import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/player_actions.dart';
import '../data/audio_player_service.dart';
import '../domain/play_mode.dart';
import 'lyric_scroll_view.dart';
import 'now_playing_bar.dart' show playerCoverHeroTag;
import 'playback_providers.dart';
import 'player_widgets.dart';
import 'queue_panel.dart';

/// 桌面端（宽屏）播放页：左侧封面 + 歌名，右侧歌词，底部进度与控制条。
///
/// 从 `player_screen.dart` 拆出：拖动进度的临时状态、更多/音量弹层都属于
/// 这套布局自己，页面上层只需要在断点处选择用它还是移动端布局。
///
/// 只摆放现有入口（收起 / 更多 / 播放模式 / 上一首 / 播放暂停 / 下一首 /
/// 收藏 / 评论 / 队列），不新增功能。
class DesktopPlayerLayout extends ConsumerStatefulWidget {
  const DesktopPlayerLayout({
    super.key,
    required this.item,
    required this.player,
    required this.mode,
    required this.artwork,
    required this.title,
    required this.artist,
    required this.quality,
    required this.stage,
  });

  final Track item;
  final AudioPlayerService player;
  final PlayMode mode;
  final String artwork;
  final String title;
  final String artist;
  final String quality;
  final PlaybackStage stage;

  @override
  ConsumerState<DesktopPlayerLayout> createState() =>
      _DesktopPlayerLayoutState();
}

class _DesktopPlayerLayoutState extends ConsumerState<DesktopPlayerLayout> {
  /// 拖动进度条时的临时值；为 null 表示没在拖。
  double? _dragValue;

  @override
  Widget build(BuildContext context) {
    final label = widget.artist.isEmpty
        ? widget.title
        : '${widget.title} - ${widget.artist}';

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.xs,
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: '收起',
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(
                  Icons.keyboard_arrow_down_rounded,
                  color: Colors.white,
                  size: 30,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '更多',
                onPressed: () => showMoreSheet(
                  context,
                  ref,
                  player: widget.player,
                  stage: widget.stage,
                ),
                icon: const Icon(
                  Icons.more_horiz_rounded,
                  color: Colors.white,
                  size: 28,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              // 左半：封面 + 歌名/歌手，整体在可用高度内居中。
              Expanded(
                flex: 5,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.xxl,
                    AppSpacing.sm,
                    AppSpacing.xl,
                    0,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxWidth: 320,
                            maxHeight: 320,
                          ),
                          child: AspectRatio(
                            aspectRatio: 1,
                            // 与迷你胶囊共用 Hero tag，桌面端同样是放大过渡。
                            child: Hero(
                              tag: playerCoverHeroTag,
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 300),
                                child: CoverArt(
                                  key: ValueKey(widget.artwork),
                                  artwork: widget.artwork,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xl),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 320),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 250),
                              layoutBuilder: (currentChild, previousChildren) =>
                                  Stack(
                                    alignment: Alignment.centerLeft,
                                    children: [
                                      ...previousChildren,
                                      ?currentChild,
                                    ],
                                  ),
                              child: SizedBox(
                                key: ValueKey(widget.title),
                                width: double.infinity,
                                child: MarqueeText(
                                  widget.title,
                                  style: const TextStyle(
                                    fontSize: AppText.displayTitle,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                            if (widget.artist.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: AppSpacing.xs,
                                ),
                                child: Text(
                                  widget.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: AppText.rowSubtitle,
                                    color: Colors.white60,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // 右半：歌词。
              Expanded(
                flex: 6,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xxl,
                  ),
                  child: LyricScrollView(
                    positionStream: widget.player.positionStream,
                  ),
                ),
              ),
            ],
          ),
        ),
        // 进度条：横向铺满，时间与音质信息沿用原来的样式。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
          child: PlayerProgressBar(
            playerPosition: widget.player.positionStream,
            playerDuration: widget.player.effectiveDurationStream,
            fallbackDuration: widget.player.effectiveDuration,
            onSeek: (d) => widget.player.seek(d),
            dragValue: _dragValue,
            onDrag: (v) => setState(() => _dragValue = v),
            centerText: '原文件 · ${widget.quality}',
          ),
        ),
        // 底部栏：左歌名/状态，中传输控制，右收藏/评论/队列。
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xxl,
            0,
            AppSpacing.xxl,
            AppSpacing.lg,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppText.rowTitle,
                        color: Colors.white,
                      ),
                    ),
                    if (widget.stage != PlaybackStage.idle)
                      Text(
                        widget.stage.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppText.rowSubtitle,
                          color: Colors.white70,
                        ),
                      ),
                  ],
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PlayModeButton(mode: widget.mode),
                  IconButton(
                    iconSize: 38,
                    color: Colors.white,
                    onPressed: () =>
                        ref.read(playerActionsProvider).skip(next: false),
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  PlayPauseButton(player: widget.player),
                  IconButton(
                    iconSize: 38,
                    color: Colors.white,
                    onPressed: () =>
                        ref.read(playerActionsProvider).skip(next: true),
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                ],
              ),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (canShowComments(ref, widget.item))
                      IconButton(
                        tooltip: '评论',
                        onPressed: () =>
                            showTrackCommentsSheet(context, ref, widget.item),
                        icon: const Icon(
                          Icons.chat_bubble_outline_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    FavoriteButton(item: widget.item),
                    IconButton(
                      iconSize: 24,
                      color: Colors.white70,
                      tooltip: '播放队列',
                      onPressed: () => showPlayQueue(context),
                      icon: const Icon(Icons.queue_music_rounded),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
