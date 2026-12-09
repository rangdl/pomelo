import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/player_actions.dart';
import '../data/audio_player_service.dart';
import '../domain/play_mode.dart';
import 'lyric_scroll_view.dart';
import 'now_playing_bar.dart' show playerCoverHeroTag;
import 'playback_providers.dart';
import 'player_popovers.dart';
import 'player_widgets.dart';
import 'queue_panel.dart';

/// 桌面端（宽屏）播放页：左侧封面 + 歌名，右侧歌词，底部进度与控制条。
///
/// 从 `player_screen.dart` 拆出：拖动进度的临时状态、音量/倍速/定时弹层都
/// 属于这套布局自己，页面上层只需要在断点处选择用它还是移动端布局。
///
/// 控制行按「高频居中、低频两侧」排布：中间是播放模式 / 定时关闭 / 上一首 /
/// 播放暂停 / 下一首 / 音量 / 倍速，左侧是收藏与评论，右侧是队列。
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

  /// 音量 / 倍速弹层的锚点与显隐。
  ///
  /// 这两个弹层贴着按钮向上弹（截图里的样子），不像移动端那样从底部升起，
  /// 所以用 [LayerLink] 把浮层锚到按钮上，而不是走 showAppModal。
  final LayerLink _volumeLink = LayerLink();
  final LayerLink _speedLink = LayerLink();
  OverlayEntry? _volumeOverlay;
  OverlayEntry? _speedOverlay;

  @override
  void dispose() {
    _volumeOverlay?.remove();
    _speedOverlay?.remove();
    super.dispose();
  }

  void _toggleVolumeOverlay() {
    if (_volumeOverlay != null) {
      _closeVolumeOverlay();
      return;
    }
    _closeSpeedOverlay();
    final overlay = Overlay.of(context);
    _volumeOverlay = OverlayEntry(
      builder: (ctx) => AnchoredPopover(
        link: _volumeLink,
        onDismiss: _closeVolumeOverlay,
        child: VolumePopover(
          source: VolumePopoverSource(
            volumeStream: widget.player.volumeStream,
            initialVolume: widget.player.volume,
            onChanged: widget.player.setVolume,
            onToggleMute: widget.player.toggleMute,
          ),
        ),
      ),
    );
    overlay.insert(_volumeOverlay!);
    setState(() {});
  }

  void _closeVolumeOverlay() {
    if (_volumeOverlay == null) return;
    _volumeOverlay!.remove();
    _volumeOverlay = null;
    if (mounted) setState(() {});
  }

  void _toggleSpeedOverlay() {
    if (_speedOverlay != null) {
      _closeSpeedOverlay();
      return;
    }
    _closeVolumeOverlay();
    final overlay = Overlay.of(context);
    _speedOverlay = OverlayEntry(
      builder: (ctx) => AnchoredPopover(
        link: _speedLink,
        onDismiss: _closeSpeedOverlay,
        child: SpeedPopover(
          source: SpeedPopoverSource(
            speedStream: widget.player.speedStream,
            initialSpeed: widget.player.speed,
            onChanged: widget.player.setSpeed,
          ),
        ),
      ),
    );
    overlay.insert(_speedOverlay!);
    setState(() {});
  }

  void _closeSpeedOverlay() {
    if (_speedOverlay == null) return;
    _speedOverlay!.remove();
    _speedOverlay = null;
    if (mounted) setState(() {});
  }

  /// 定时关闭：沿用设置页那套选项。
  Future<void> _pickSleepTimer() async {
    final active = ref.read(sleepTimerProvider) != null;
    final minutes = await showSelectionSheet<int>(
      context: context,
      title: '定时关闭',
      current: null,
      options: [
        for (final m in const [15, 30, 45, 60, 90])
          SelectionOption(value: m, label: '$m 分钟后暂停'),
        if (active) const SelectionOption(value: 0, label: '关闭定时器'),
      ],
    );
    if (minutes == null || !mounted) return;
    final notifier = ref.read(sleepTimerProvider.notifier);
    if (minutes == 0) {
      notifier.cancel();
      return;
    }
    notifier.start(Duration(minutes: minutes));
    TopToast.show('$minutes 分钟后暂停播放');
  }

  /// 刷新播放链接：先确认再执行，避免误点把正在放的歌打断。
  Future<void> _confirmRefreshLink() async {
    if (widget.stage.isBusy) return;
    final confirmed = await showAppConfirm(
      context: context,
      title: '刷新播放链接',
      message: '将丢弃当前播放链接并向音源重新获取，短暂中断播放。确定继续？',
      confirmLabel: '刷新',
    );
    if (confirmed != true || !mounted) return;
    await ref.read(playerActionsProvider).refreshCurrent();
  }

  @override
  Widget build(BuildContext context) {
    final sleepAt = ref.watch(sleepTimerProvider);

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
              // 刷新链接原先在右上角「更多」里；那个弹层已拆掉，入口收到这里。
              IconButton(
                tooltip: widget.stage.isBusy ? '正在获取播放链接…' : '刷新播放链接',
                onPressed: widget.stage.isBusy ? null : _confirmRefreshLink,
                icon: Icon(
                  Icons.refresh_rounded,
                  color: widget.stage.isBusy ? Colors.white38 : Colors.white,
                  size: 26,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Row(
            children: [
              // 左半：封面，在可用高度内居中。
              //
              // 歌名与歌手在封面上方已经有（大标题 + 副标题），不再重复。
              Expanded(
                flex: 5,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.xxl,
                    AppSpacing.sm,
                    AppSpacing.xl,
                    0,
                  ),
                  child: Center(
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
                                layoutBuilder:
                                    (currentChild, previousChildren) => Stack(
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
        // 进度条 + 状态提示。
        //
        // 歌名与歌手在左半区已经有（大标题 + 副标题），这里不再重复一遍；
        // 状态提示（取链/换源/失败）移到进度条正下方、靠左，并给固定高度，
        // 文案出现与消失都不会让下面控制行上下跳动。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              PlayerProgressBar(
                playerPosition: widget.player.positionStream,
                playerDuration: widget.player.effectiveDurationStream,
                fallbackDuration: widget.player.effectiveDuration,
                onSeek: (d) => widget.player.seek(d),
                dragValue: _dragValue,
                onDrag: (v) => setState(() => _dragValue = v),
                centerText: '原文件 · ${widget.quality}',
              ),
              SizedBox(
                height: _statusLineHeight,
                // preparing 的 label 为空：它只是进度通道占位，不该在界面上
                // 留一个空的 Text 节点。
                child: widget.stage.label.isEmpty
                    ? null
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          widget.stage.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: AppText.compact,
                            color: Colors.white70,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
        // 底部控制行：左侧收藏/评论，中间播放控制与工具按钮，右侧队列。
        //
        // 三段都用 Expanded 且 flex 相同，中间那组才真正落在页面中线上；
        // 不能只靠左右内容宽度撑——歌名去掉后就撑不住了。
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xxl,
            AppSpacing.sm,
            AppSpacing.xxl,
            AppSpacing.lg,
          ),
          child: Row(
            children: [
              // 左：收藏、评论。
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.start,
                  children: [
                    FavoriteButton(item: widget.item),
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
                  ],
                ),
              ),
              // 中：播放模式 / 定时关闭 / 上一首 / 播放暂停 / 下一首 /
              // 音量 / 倍速。定时关闭与播放模式分列两侧，和下一首、上一首
              // 一一对应；音量与倍速同理，对称排开。
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PlayModeButton(mode: widget.mode),
                  _SleepTimerButton(
                    active: sleepAt != null,
                    onPressed: _pickSleepTimer,
                  ),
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
                  CompositedTransformTarget(
                    link: _volumeLink,
                    child: _ToolIconButton(
                      tooltip: '音量',
                      icon: Icons.volume_up_rounded,
                      active: _volumeOverlay != null,
                      onPressed: _toggleVolumeOverlay,
                    ),
                  ),
                  CompositedTransformTarget(
                    link: _speedLink,
                    child: _ToolIconButton(
                      tooltip: '倍速播放',
                      icon: Icons.speed_rounded,
                      active: _speedOverlay != null,
                      onPressed: _toggleSpeedOverlay,
                    ),
                  ),
                ],
              ),
              // 右：播放队列。
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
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

/// 进度条下单行状态提示的固定高度。
const double _statusLineHeight = 18;

/// 工具图标按钮（音量 / 倍速）：弹层打开时高亮成主题色。
class _ToolIconButton extends StatelessWidget {
  const _ToolIconButton({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      iconSize: 24,
      tooltip: tooltip,
      color: active ? Theme.of(context).colorScheme.primary : Colors.white70,
      onPressed: onPressed,
      icon: Icon(icon),
    );
  }
}

/// 定时关闭按钮：开启时高亮并带一个小圆点角标。
class _SleepTimerButton extends StatelessWidget {
  const _SleepTimerButton({required this.active, required this.onPressed});

  final bool active;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      iconSize: 24,
      tooltip: '定时关闭',
      color: active ? scheme.primary : Colors.white70,
      onPressed: onPressed,
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          const Icon(Icons.timer_outlined),
          if (active)
            Positioned(
              right: -2,
              top: -2,
              child: Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  shape: BoxShape.circle,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
