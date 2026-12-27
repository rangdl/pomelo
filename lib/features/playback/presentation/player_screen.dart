import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/share/share_actions.dart';
import '../../../shared/ui/motion.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/compat/media_adapter.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/player_actions.dart';
import '../application/player_fullscreen.dart';
import '../domain/playback_output.dart';
import '../domain/play_mode.dart';
import 'desktop_player_layout.dart';
import 'lyric_scroll_view.dart';
import 'now_playing_bar.dart' show playerCoverHeroTag;
import 'playback_providers.dart';
import 'player_widgets.dart';
import 'queue_panel.dart';

/// 沉浸式全屏播放页。
///
/// 竖向三段式:上部封面(适度大小、不铺满),中部歌词(约三行,当前行大、
/// 上下行小),下部歌名-进度-控制。背景是封面的模糊暗化版,保证整体沉浸感。
///
/// 点歌词区可隐藏封面、把上半区整块让给歌词（此时歌词占满且可自由滚动），
/// 再点切回封面布局。封面可见时歌词区不接竖向拖拽，下滑手势留给外层
/// 「下拉关闭播放页」。
class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key});

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  double? _dragValue;

  /// 是否处于「隐藏封面、歌词铺满」模式（点歌词区切换）。
  bool _lyricFullscreen = false;

  /// 全屏控制器与当前全屏状态（字段值跟随监听，dispose 时不碰 ref）。
  late final PlayerFullscreenController _fullscreen;
  late final ProviderSubscription<bool> _fullscreenSub;
  bool _fullscreenOn = false;

  @override
  void initState() {
    super.initState();
    _fullscreen = ref.read(playerFullscreenProvider.notifier);
    _fullscreenOn = ref.read(playerFullscreenProvider);
    _fullscreenSub = ref.listenManual<bool>(playerFullscreenProvider, (
      _,
      next,
    ) {
      _fullscreenOn = next;
    });
  }

  @override
  void dispose() {
    _fullscreenSub.close();
    // 退出播放页时还原全屏：否则主窗口会留在全屏状态。
    if (_fullscreenOn) unawaited(_fullscreen.exit());
    super.dispose();
  }

  void _toggleLyricFullscreen() {
    setState(() => _lyricFullscreen = !_lyricFullscreen);
  }

  /// 状态文案行的固定高度：无论有没有文案都占这么多，布局不会跳动。
  /// 高度取得和下面的间距相当，空闲时这段留白就当作歌名与进度条的间隔，
  /// 不会凭空多出一截空白。
  static const double _stageLineHeight = 16;

  @override
  Widget build(BuildContext context) {
    final item = ref.watch(nowPlayingProvider);
    final player = ref.watch(playbackOutputProvider);
    final mode = ref.watch(playModeProvider);
    // 提到顶层：顶部栏的「更多」与歌名行的控制都要用它判断忙碌态。
    final stage = ref.watch(playbackStageProvider);

    if (item == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('正在播放')),
        body: const Center(child: Text('当前没有播放内容')),
      );
    }

    final artwork = item.artwork;
    final title = item.title.isEmpty ? '未知歌曲' : item.title;
    final artist = item.artist;
    final quality = ref.watch(audioQualityProvider).label;
    final fullscreen = ref.watch(playerFullscreenProvider);

    // 桌面端（宽屏）用「左封面 + 右歌词 + 底部控制条」的横向布局。
    if (context.band == WidthBand.md || context.band == WidthBand.lg) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            BlurredBackdrop(artwork: artwork),
            SafeArea(
              child: DesktopPlayerLayout(
                item: item,
                player: player,
                mode: mode,
                artwork: artwork,
                title: title,
                artist: artist,
                quality: quality,
                stage: stage,
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.black,
      // 全屏铺满，不再做顶部圆角（避免顶部左右两个角被裁出缺口）。
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 背景:封面的模糊暗化版,营造沉浸感(不抢前景)。
          BlurredBackdrop(artwork: artwork),
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 矮窗口(如桌面小窗)下把空间让给歌词,避免封面把歌词挤没。
                final short = constraints.maxHeight < 620;
                final coverFlex = short ? 4 : 6;
                final lyricFlex = short ? 3 : 2;
                return Column(
                  children: [
                    // 顶部栏：左侧收起，右侧全屏/分享/更多。
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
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
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: fullscreen ? '退出全屏' : '全屏',
                              onPressed: () => ref
                                  .read(playerFullscreenProvider.notifier)
                                  .toggle(),
                              icon: Icon(
                                fullscreen
                                    ? Icons.fullscreen_exit_rounded
                                    : Icons.fullscreen_rounded,
                                color: AppOverlay.onMediaHigh,
                                size: 26,
                              ),
                            ),
                            IconButton(
                              tooltip: '分享',
                              onPressed: () => shareTrack(
                                context,
                                item,
                                link: shareLinkOfTrack(item),
                              ),
                              icon: const Icon(
                                Icons.share_rounded,
                                color: AppOverlay.onMediaHigh,
                                size: 24,
                              ),
                            ),
                            IconButton(
                              tooltip: '更多',
                              onPressed: () => showMoreSheet(
                                context,
                                ref,
                                player: player,
                                stage: stage,
                                nowPlaying: item,
                              ),
                              icon: const Icon(
                                Icons.more_horiz_rounded,
                                color: AppOverlay.onMediaHigh,
                                size: 28,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    // 上部:封面主图。点歌词区会隐藏封面、把这块让给歌词。
                    // 切歌时交叉淡入淡出过渡。
                    //
                    // 隐藏时整段子树移除（Expanded 的 flex 为 0 仍会按自身
                    // 约束布局，封面不会真的让出空间），歌词区随之接管。
                    if (!_lyricFullscreen)
                      Expanded(
                        flex: coverFlex,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.xxl,
                            0,
                            AppSpacing.xxl,
                            AppSpacing.sm,
                          ),
                          child: Center(
                            child: AspectRatio(
                              aspectRatio: 1,
                              child: Hero(
                                tag: playerCoverHeroTag,
                                child: AnimatedSwitcher(
                                  duration: AppMotion.of(
                                    context,
                                    AppMotion.emphasized,
                                  ),
                                  child: CoverArt(
                                    key: ValueKey(artwork),
                                    artwork: artwork,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // 中部:歌词滚动区。点一下让歌词占满上半区（隐藏封面），
                    // 再点一下切回封面布局；歌词全屏时还允许竖向滚动。
                    Expanded(
                      flex: _lyricFullscreen
                          ? coverFlex + lyricFlex
                          : lyricFlex,
                      child: GestureDetector(
                        // 整块歌词区都响应点击：行内文字不拦截，点哪里都算。
                        behavior: HitTestBehavior.opaque,
                        onTap: _toggleLyricFullscreen,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xl,
                          ),
                          child: LyricScrollView(
                            positionStream: player.positionStream,
                            playingStream: player.playingStream,
                            playing: player.playing,
                            bufferingStream: player.bufferingStream,
                            buffering: player.buffering,
                            // 歌词全屏时可自由滚动；封面可见时不接竖动手势，
                            // 把下滑留给外层关闭页面。
                            scrollable: _lyricFullscreen,
                          ),
                        ),
                      ),
                    ),
                    // 下部:歌名-歌手 / 收藏·队列 / 进度 / 控制(整体上移)。
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.xl,
                        0,
                        AppSpacing.xl,
                        AppSpacing.xl,
                      ),
                      child: _buildControls(
                        context,
                        item,
                        player,
                        mode,
                        title,
                        artist,
                        quality,
                        stage,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  static String _statusLabel(PlaybackOutput player, PlaybackStage stage) {
    if (player.isRemote) return '正在投送到 ${player.remoteName ?? '远端设备'}';
    return stage.label;
  }

  /// 底部信息与控制区。
  Widget _buildControls(
    BuildContext context,
    Track item,
    PlaybackOutput player,
    PlayMode mode,
    String title,
    String artist,
    String quality,
    PlaybackStage stage,
  ) {
    final label = artist.isEmpty ? title : '$title - $artist';
    // 信息区与进度/控制行统一用 12 间距，避免歌名行与进度条之间比
    // 进度条与按钮之间更松散而显得割裂。
    const gap = SizedBox(height: AppSpacing.md);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 歌名（一行，超长滚动） + 收藏/刷新/队列，按钮与歌名行垂直居中对齐。
        Row(
          children: [
            Expanded(
              // 切歌时歌名交叉淡入淡出。
              child: AnimatedSwitcher(
                duration: AppMotion.of(context, AppMotion.standard),
                // 默认 Stack 居中对齐会把整块文字推到中间,这里改为左对齐。
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  alignment: Alignment.centerLeft,
                  children: [...previousChildren, ?currentChild],
                ),
                child: SizedBox(
                  key: ValueKey(label),
                  width: double.infinity,
                  child: MarqueeText(
                    label,
                    style: const TextStyle(
                      fontSize: AppText.displayTitle,
                      fontWeight: FontWeight.w700,
                      color: AppOverlay.onMediaHigh,
                    ),
                  ),
                ),
              ),
            ),
            // 评论：只有来源插件实现了 getMusicComments 才出现，
            // 避免点了才报「不支持」。
            if (canShowComments(ref, item))
              IconButton(
                tooltip: '评论',
                onPressed: () => showTrackCommentsSheet(context, ref, item),
                icon: const Icon(
                  Icons.chat_bubble_outline_rounded,
                  color: AppOverlay.onMediaHigh,
                  size: 24,
                ),
              ),
            FavoriteButton(item: item),
          ],
        ),
        // 状态行：永远占固定高度（有文案左对齐显示，无文案留空）。
        // 用固定高度而不是 AnimatedSize：文案长短、有无都不改变布局，
        // 歌名行与进度条之间的间距保持不变，UI 结构不会被撑变形。
        // 下面不再额外加 gap：这一行本身就充当歌名与进度条之间的间隔，
        // 空闲时那 16 的高度就是间距，不会多出一截空白。
        SizedBox(
          height: _stageLineHeight,
          // 投送时优先展示远端设备名；否则展示取链阶段文案。
          // preparing 的 label 为空：它只是进度通道占位，不该在界面上
          // 留一个空的 Text 节点。
          child: _statusLabel(player, stage).isEmpty
              ? null
              : Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _statusLabel(player, stage),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: AppOverlay.onMediaMedium,
                    ),
                  ),
                ),
        ),
        // 进度条。
        PlayerProgressBar(
          playerPosition: player.positionStream,
          playerDuration: player.effectiveDurationStream,
          fallbackDuration: player.effectiveDuration,
          onSeek: (d) => player.seek(d),
          dragValue: _dragValue,
          onDrag: (v) => setState(() => _dragValue = v),
          centerText: '原文件 · $quality',
        ),
        gap,
        // 传输控制行。
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            PlayModeButton(mode: mode),
            IconButton(
              iconSize: 38,
              color: AppOverlay.onMediaHigh,
              tooltip: '上一首',
              onPressed: () =>
                  ref.read(playerActionsProvider).skip(next: false),
              icon: const Icon(Icons.skip_previous_rounded),
            ),
            PlayPauseButton(player: player),
            IconButton(
              iconSize: 38,
              color: AppOverlay.onMediaHigh,
              tooltip: '下一首',
              onPressed: () => ref.read(playerActionsProvider).skip(next: true),
              icon: const Icon(Icons.skip_next_rounded),
            ),
            // 播放队列：与左侧的播放模式按钮对称，音量已收进右上角菜单。
            IconButton(
              iconSize: 24,
              color: AppOverlay.onMediaMedium,
              tooltip: '播放队列',
              onPressed: () => showPlayQueue(context),
              icon: const Icon(Icons.queue_music_rounded),
            ),
          ],
        ),
      ],
    );
  }
}
