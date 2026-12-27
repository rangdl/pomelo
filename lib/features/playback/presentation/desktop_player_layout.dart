import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/share/share_actions.dart';
import '../../../shared/ui/motion.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/compat/media_adapter.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/player_actions.dart';
import '../application/player_fullscreen.dart';
import '../domain/playback_output.dart';
import '../domain/play_mode.dart';
import 'lyric_controls.dart';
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
  final PlaybackOutput player;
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
  ///
  /// **不用 [OverlayEntry]**：播放页路由是 `maintainState: true`，浮层若挂到
  /// [Overlay.of] 上，播放页被遮挡时 OverlayEntry 的 `scheduleLayoutCallback`
  /// 会撞上 `debugNeedsLayout` 断言（rendering/object.dart 里明确提到
  /// 「obstructed OverlayEntries with maintainState」这一场景）。浮层改成
  /// 本页 Stack 里的普通子节点，路由被遮挡时整棵子树一起暂停，不会触发断言。
  final LayerLink _volumeLink = LayerLink();
  final LayerLink _speedLink = LayerLink();
  bool _volumeOpen = false;
  bool _speedOpen = false;

  void _toggleVolumeOverlay() {
    setState(() {
      _volumeOpen = !_volumeOpen;
      if (_volumeOpen) _speedOpen = false;
    });
  }

  void _closeVolumeOverlay() {
    if (!_volumeOpen) return;
    setState(() => _volumeOpen = false);
  }

  void _toggleSpeedOverlay() {
    setState(() {
      _speedOpen = !_speedOpen;
      if (_speedOpen) _volumeOpen = false;
    });
  }

  void _closeSpeedOverlay() {
    if (!_speedOpen) return;
    setState(() => _speedOpen = false);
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
    TopToast.info('$minutes 分钟后暂停播放');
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
    final fullscreen = ref.watch(playerFullscreenProvider);

    // 浮层画在本页 Stack 的最上层：位置由按钮上的 LayerLink 决定，
    // 不依赖 Navigator 的 Overlay（见字段注释）。
    //
    // StackFit.expand 是必须的：默认 loose 时非 positioned 子节点只能拿到
    // 松约束、按内容大小撑开自身，浮层那层的遮罩就只会覆盖面板大小，
    // 面板的点击区域也跟着错位——表现为滑块拖不动、按钮点不了。
    return Stack(
      fit: StackFit.expand,
      children: [
        Column(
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
                      color: AppOverlay.onMediaHigh,
                      size: 30,
                    ),
                  ),
                  const Spacer(),
                  // 刷新链接原先在右上角「更多」里；那个弹层已拆掉，入口收到这里。
                  // 忙碌时用转圈代替变灰，让用户知道真的在取链。
                  IconButton(
                    tooltip: widget.stage.isBusy ? '正在获取播放链接…' : '刷新播放链接',
                    onPressed: widget.stage.isBusy ? null : _confirmRefreshLink,
                    icon: widget.stage.isBusy
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              valueColor: AlwaysStoppedAnimation(
                                AppOverlay.onMediaMedium,
                              ),
                            ),
                          )
                        : const Icon(
                            Icons.refresh_rounded,
                            color: AppOverlay.onMediaHigh,
                            size: 26,
                          ),
                  ),
                  IconButton(
                    tooltip: '分享',
                    onPressed: () => shareTrack(
                      context,
                      widget.item,
                      link: shareLinkOfTrack(widget.item),
                    ),
                    icon: const Icon(
                      Icons.share_rounded,
                      color: AppOverlay.onMediaHigh,
                      size: 24,
                    ),
                  ),
                  IconButton(
                    tooltip: fullscreen ? '退出全屏' : '全屏',
                    onPressed: () =>
                        ref.read(playerFullscreenProvider.notifier).toggle(),
                    icon: Icon(
                      fullscreen
                          ? Icons.fullscreen_exit_rounded
                          : Icons.fullscreen_rounded,
                      color: AppOverlay.onMediaHigh,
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
                                      duration: AppMotion.of(
                                        context,
                                        AppMotion.emphasized,
                                      ),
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
                                    duration: AppMotion.of(
                                      context,
                                      AppMotion.standard,
                                    ),
                                    layoutBuilder:
                                        (currentChild, previousChildren) =>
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
                                          color: AppOverlay.onMediaHigh,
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
                                          color: AppOverlay.onMediaMedium,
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
                      // 歌词右上角叠一组「显示模式 / 来源」按钮。
                      // 用 Stack 而不是占布局高度：按钮不能挤压歌词区。
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: LyricScrollView(
                              positionStream: widget.player.positionStream,
                              playingStream: widget.player.playingStream,
                              playing: widget.player.playing,
                              bufferingStream: widget.player.bufferingStream,
                              buffering: widget.player.buffering,
                            ),
                          ),
                          Positioned(
                            top: 0,
                            right: 0,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: const [
                                LyricDisplayModeButton(),
                                LyricSourceButton(),
                              ],
                            ),
                          ),
                        ],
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
                                color: AppOverlay.onMediaMedium,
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
            //
            // 顶部不留 padding：空状态行本身已经占了 18，再加一段会显得进度条
            // 与按钮之间空出一大块。
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xxl,
                0,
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
                            onPressed: () => showTrackCommentsSheet(
                              context,
                              ref,
                              widget.item,
                            ),
                            icon: const Icon(
                              Icons.chat_bubble_outline_rounded,
                              color: AppOverlay.onMediaHigh,
                              size: 24,
                            ),
                          ),
                      ],
                    ),
                  ),
                  // 中：定时关闭 / 播放模式 / 上一首 / 播放暂停 / 下一首 /
                  // 音量 / 倍速。左半是「播放策略」（定时关闭、播放模式），
                  // 右半是「对这首歌的操作」（音量、倍速），传输控制居中。
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _SleepTimerButton(
                        active: sleepAt != null,
                        onPressed: _pickSleepTimer,
                      ),
                      PlayModeButton(mode: widget.mode),
                      IconButton(
                        iconSize: 38,
                        color: AppOverlay.onMediaHigh,
                        tooltip: '上一首',
                        onPressed: () =>
                            ref.read(playerActionsProvider).skip(next: false),
                        icon: const Icon(Icons.skip_previous_rounded),
                      ),
                      PlayPauseButton(player: widget.player),
                      IconButton(
                        iconSize: 38,
                        color: AppOverlay.onMediaHigh,
                        tooltip: '下一首',
                        onPressed: () =>
                            ref.read(playerActionsProvider).skip(next: true),
                        icon: const Icon(Icons.skip_next_rounded),
                      ),
                      CompositedTransformTarget(
                        link: _volumeLink,
                        child: _ToolIconButton(
                          tooltip: '音量',
                          icon: Icons.volume_up_rounded,
                          active: _volumeOpen,
                          onPressed: _toggleVolumeOverlay,
                        ),
                      ),
                      CompositedTransformTarget(
                        link: _speedLink,
                        child: _ToolIconButton(
                          tooltip: '倍速播放',
                          icon: Icons.speed_rounded,
                          active: _speedOpen,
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
                          color: AppOverlay.onMediaMedium,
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
        ),
        // 浮层：只在这两个开关打开时存在，不给整页常驻一层遮罩。
        if (_volumeOpen)
          PopoverLayer(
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
        if (_speedOpen)
          PopoverLayer(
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
      ],
    );
  }
}

/// 进度条下单行状态提示的固定高度。
///
/// 够放一行 12 号字即可。高度固定是为了文案出现/消失时不推挤下面控制行，
/// 但不能给得过大——空着的时候它就是一整段空白。
const double _statusLineHeight = 16;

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
      color: active
          ? Theme.of(context).colorScheme.primary
          : AppOverlay.onMediaMedium,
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
      color: active ? scheme.primary : AppOverlay.onMediaMedium,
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
