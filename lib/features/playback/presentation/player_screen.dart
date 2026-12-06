import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/ui/duration_fmt.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/player_actions.dart';
import '../data/audio_player_service.dart';
import '../data/lrc_parser.dart';
import '../data/media_proxy_server.dart';
import '../domain/play_mode.dart';
import 'now_playing_bar.dart' show playerCoverHeroTag;
import 'playback_providers.dart';

/// 沉浸式全屏播放页。
///
/// 竖向三段式:上部封面(适度大小、不铺满),中部歌词(约三行,当前行大、
/// 上下行小),下部歌名-进度-控制。背景是封面的模糊暗化版,保证整体沉浸感。
///
/// 点封面可隐藏封面、把上半区整块让给歌词（此时歌词占满且可自由滚动），
/// 再点切回封面布局。封面可见时歌词区不接竖向拖拽，下滑手势留给外层
/// 「下拉关闭播放页」。
class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key});

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  double? _dragValue;

  /// 是否处于「隐藏封面、歌词铺满」模式（点封面切换）。
  bool _lyricFullscreen = false;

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
    final player = ref.watch(audioPlayerProvider);
    final mode = ref.watch(playModeProvider);
    final queue = ref.watch(playQueueProvider);
    final queueIndex = ref.read(playQueueProvider.notifier).index;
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

    // 桌面端（宽屏）用「左封面 + 右歌词 + 底部控制条」的横向布局。
    if (context.windowClass == WindowClass.expanded) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            _BlurredBackdrop(artwork: artwork),
            SafeArea(
              child: _buildDesktopBody(
                item: item,
                player: player,
                mode: mode,
                queue: queue,
                queueIndex: queueIndex,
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
          _BlurredBackdrop(artwork: artwork),
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                // 矮窗口(如桌面小窗)下把空间让给歌词,避免封面把歌词挤没。
                final short = constraints.maxHeight < 620;
                final coverFlex = short ? 4 : 6;
                final lyricFlex = short ? 3 : 2;
                return Column(
                  children: [
                    // 顶部栏：左侧收起，右侧更多（刷新链接 / 音量）。
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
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
                        IconButton(
                          tooltip: '更多',
                          onPressed: () =>
                              _showMoreSheet(player, stage, queue, queueIndex),
                          icon: const Icon(
                            Icons.more_horiz_rounded,
                            color: Colors.white,
                            size: 28,
                          ),
                        ),
                      ],
                    ),
                    // 上部:封面主图。点一下隐藏封面、把这块让给歌词；
                    // 再点一次恢复。切歌时交叉淡入淡出过渡。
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
                              // 点封面切换歌词全屏。用 GestureDetector 而不是
                              // InkWell：封面是图片，不要水波纹。
                              child: GestureDetector(
                                onTap: _toggleLyricFullscreen,
                                // Hero 只包住 AnimatedSwitcher：飞行中显示的
                                // 是终点（本页）的 child，外面再套一层会和
                                // 切歌动画互相干扰。
                                child: Hero(
                                  tag: playerCoverHeroTag,
                                  child: AnimatedSwitcher(
                                    duration: const Duration(milliseconds: 300),
                                    child: _CoverArt(
                                      key: ValueKey(artwork),
                                      artwork: artwork,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // 中部:歌词滚动区。歌词全屏模式下占满封面让出的空间，
                    // 并允许竖向滚动（此时外层不再拦截竖动手势）。
                    Expanded(
                      flex: _lyricFullscreen
                          ? coverFlex + lyricFlex
                          : lyricFlex,
                      child: GestureDetector(
                        // 歌词全屏时点空白背景切回封面布局。
                        behavior: HitTestBehavior.opaque,
                        onTap: _lyricFullscreen ? _toggleLyricFullscreen : null,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xl,
                          ),
                          child: _LyricScrollView(
                            positionStream: player.positionStream,
                            onSeek: (d) => player.seek(d),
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

  /// 桌面端（宽屏）播放页：左侧封面 + 歌名，右侧歌词，底部进度与控制条。
  ///
  /// 只摆放现有入口（收起 / 更多 / 播放模式 / 上一首 / 播放暂停 / 下一首 /
  /// 收藏 / 评论 / 队列），不新增功能。
  Widget _buildDesktopBody({
    required Track item,
    required AudioPlayerService player,
    required PlayMode mode,
    required List<Track> queue,
    required int queueIndex,
    required String artwork,
    required String title,
    required String artist,
    required String quality,
    required PlaybackStage stage,
  }) {
    final label = artist.isEmpty ? title : '$title - $artist';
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
                onPressed: () =>
                    _showMoreSheet(player, stage, queue, queueIndex),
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
                                child: _CoverArt(
                                  key: ValueKey(artwork),
                                  artwork: artwork,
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
                                key: ValueKey(title),
                                width: double.infinity,
                                child: MarqueeText(
                                  title,
                                  style: const TextStyle(
                                    fontSize: AppText.displayTitle,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                            if (artist.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: AppSpacing.xs,
                                ),
                                child: Text(
                                  artist,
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
                  child: _LyricScrollView(
                    positionStream: player.positionStream,
                    onSeek: (d) => player.seek(d),
                  ),
                ),
              ),
            ],
          ),
        ),
        // 进度条：横向铺满，时间与音质信息沿用原来的样式。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
          child: _ProgressBar(
            playerPosition: player.positionStream,
            playerDuration: player.effectiveDurationStream,
            fallbackDuration: player.effectiveDuration,
            onSeek: (d) => player.seek(d),
            dragValue: _dragValue,
            onDrag: (v) => setState(() => _dragValue = v),
            centerText: '原文件 · $quality',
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
                    if (stage != PlaybackStage.idle)
                      Text(
                        stage.label,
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
                  _PlayModeButton(mode: mode),
                  IconButton(
                    iconSize: 38,
                    color: Colors.white,
                    onPressed: () =>
                        ref.read(playerActionsProvider).skip(next: false),
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  _PlayPauseButton(player: player),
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
                    if (_canShowComments(ref, item))
                      IconButton(
                        tooltip: '评论',
                        onPressed: () =>
                            showTrackCommentsSheet(context, ref, item),
                        icon: const Icon(
                          Icons.chat_bubble_outline_rounded,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    _FavoriteButton(item: item),
                    IconButton(
                      iconSize: 24,
                      color: Colors.white70,
                      tooltip: '播放队列',
                      onPressed: _showQueue,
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

  /// 底部信息与控制区。
  Widget _buildControls(
    Track item,
    AudioPlayerService player,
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
                duration: const Duration(milliseconds: 250),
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
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ),
            // 评论：只有来源插件实现了 getMusicComments 才出现，
            // 避免点了才报「不支持」。
            if (_canShowComments(ref, item))
              IconButton(
                tooltip: '评论',
                onPressed: () => showTrackCommentsSheet(context, ref, item),
                icon: const Icon(
                  Icons.chat_bubble_outline_rounded,
                  color: Colors.white,
                  size: 24,
                ),
              ),
            _FavoriteButton(item: item),
          ],
        ),
        // 状态行：永远占固定高度（有文案左对齐显示，无文案留空）。
        // 用固定高度而不是 AnimatedSize：文案长短、有无都不改变布局，
        // 歌名行与进度条之间的间距保持不变，UI 结构不会被撑变形。
        // 下面不再额外加 gap：这一行本身就充当歌名与进度条之间的间隔，
        // 空闲时那 16 的高度就是间距，不会多出一截空白。
        SizedBox(
          height: _stageLineHeight,
          child: stage == PlaybackStage.idle
              ? null
              : Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    stage.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: Colors.white70,
                    ),
                  ),
                ),
        ),
        // 进度条。
        _ProgressBar(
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
            _PlayModeButton(mode: mode),
            IconButton(
              iconSize: 38,
              color: Colors.white,
              onPressed: () =>
                  ref.read(playerActionsProvider).skip(next: false),
              icon: const Icon(Icons.skip_previous_rounded),
            ),
            _PlayPauseButton(player: player),
            IconButton(
              iconSize: 38,
              color: Colors.white,
              onPressed: () => ref.read(playerActionsProvider).skip(next: true),
              icon: const Icon(Icons.skip_next_rounded),
            ),
            // 播放队列：与左侧的播放模式按钮对称，音量已收进右上角菜单。
            IconButton(
              iconSize: 24,
              color: Colors.white70,
              tooltip: '播放队列',
              onPressed: _showQueue,
              icon: const Icon(Icons.queue_music_rounded),
            ),
          ],
        ),
      ],
    );
  }

  /// 来源插件是否提供评论能力（决定播放页是否显示评论入口）。
  bool _canShowComments(WidgetRef ref, Track item) {
    final ownerId = item.pluginId;
    if (ownerId == null) return false;
    final repo = ref.watch(pluginRepositoryProvider).value;
    final plugin = repo?.plugins.where((p) => p.id == ownerId).firstOrNull;
    return plugin?.supportedMethods.contains('getMusicComments') ?? false;
  }

  /// 右上角「更多」：从底部弹出的操作面板。
  ///
  /// 低频操作（刷新链接、音量）集中在这里，歌名行与控制行只留高频入口。
  void _showMoreSheet(
    AudioPlayerService player,
    PlaybackStage stage,
    List<Track> queue,
    int queueIndex,
  ) {
    showAppModal<void>(
      context: context,
      title: '更多',
      body: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.refresh_rounded),
            title: Text(stage.isBusy ? '正在获取播放链接…' : '刷新播放链接'),
            subtitle: const Text('丢弃当前链接，重新向音源获取'),
            // 取链进行中禁用，避免重复触发。
            enabled: !stage.isBusy,
            onTap: stage.isBusy
                ? null
                : () {
                    Navigator.pop(ctx);
                    ref.read(playerActionsProvider).refreshCurrent();
                  },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.volume_up_rounded),
            title: const Text('音量'),
            subtitle: StreamBuilder<double>(
              stream: player.volumeStream,
              initialData: player.volume,
              builder: (_, snap) => Text('${(snap.data ?? 100).round()}%'),
            ),
            onTap: () {
              Navigator.pop(ctx);
              _showVolume(player.volumeStream, player);
            },
          ),
        ],
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  /// 音量弹层。
  void _showVolume(Stream<double> volumeStream, AudioPlayerService player) {
    // 弹层背景走主题(跟随亮/暗模式),不写死深色。
    showAppModal<void>(
      context: context,
      title: '音量',
      body: (ctx) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 点击喇叭图标静音 / 取消静音。
          StreamBuilder<double>(
            stream: volumeStream,
            initialData: player.volume,
            builder: (context, snap) {
              final vol = (snap.data ?? 100.0).clamp(0.0, 100.0);
              return IconButton(
                tooltip: vol <= 0 ? '取消静音' : '静音',
                onPressed: player.toggleMute,
                icon: Icon(
                  vol <= 0
                      ? Icons.volume_off_rounded
                      : vol < 50
                      ? Icons.volume_down_rounded
                      : Icons.volume_up_rounded,
                ),
              );
            },
          ),
          Flexible(
            child: StreamBuilder<double>(
              stream: volumeStream,
              initialData: player.volume,
              builder: (context, snap) {
                final vol = (snap.data ?? 100.0).clamp(0.0, 100.0).toDouble();
                return Slider(
                  value: vol,
                  max: 100,
                  onChanged: (v) => player.setVolume(v),
                );
              },
            ),
          ),
          const Icon(Icons.volume_up_rounded),
        ],
      ),
    );
  }

  /// 队列内容：桌面端放进右侧面板，移动端放进底部弹层。
  Widget _buildQueuePanel(BuildContext ctx) {
    return Consumer(
      builder: (ctx, ref, _) {
        final items = ref.watch(playQueueProvider);
        final index = ref.read(playQueueProvider.notifier).index;
        if (items.isEmpty) return const Center(child: Text('队列为空'));
        return Column(
          children: [
            Row(
              children: [
                Text(
                  '共 ${items.length} 首',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () {
                    ref.read(playQueueProvider.notifier).clear();
                    ref.read(audioPlayerProvider).stop();
                    Navigator.pop(ctx);
                  },
                  icon: const Icon(Icons.delete_sweep_rounded, size: 18),
                  label: const Text('清空'),
                ),
              ],
            ),
            Expanded(
              child: ReorderableListView.builder(
                itemCount: items.length,
                // 列表头的 to 已是「移除后」的位置。
                onReorderItem: (from, to) {
                  final queue = ref.read(playQueueProvider.notifier);
                  queue.move(from, to);
                  ref.read(audioPlayerProvider).updateQueueIndex(queue.index);
                },
                itemBuilder: (ctx, i) {
                  final it = items[i];
                  final current = i == index;
                  return ListTile(
                    key: ValueKey('${it.identity ?? it.id}:$i'),
                    selected: current,
                    leading: current
                        ? const Icon(Icons.volume_up_rounded)
                        : Text('${i + 1}'),
                    title: Text(
                      it.title.isEmpty ? '未知' : it.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      it.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      ref.read(playQueueProvider.notifier).jumpTo(i);
                      ref.read(playerActionsProvider).safePlay(it);
                    },
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: '从队列移除',
                          icon: const Icon(Icons.close_rounded, size: 20),
                          onPressed: () {
                            final wasCurrent = i == index;
                            final newIndex = ref
                                .read(playQueueProvider.notifier)
                                .removeAt(i);
                            final updated = ref.read(playQueueProvider);
                            if (updated.isEmpty) {
                              Navigator.pop(ctx);
                              ref.read(audioPlayerProvider).stop();
                              return;
                            }
                            if (wasCurrent) {
                              Navigator.pop(ctx);
                              ref
                                  .read(playerActionsProvider)
                                  .safePlay(updated[newIndex]);
                            }
                          },
                        ),
                        // 桌面端用鼠标也能直接拖动排序。
                        ReorderableDragStartListener(
                          index: i,
                          child: const Padding(
                            padding: EdgeInsets.only(left: 8),
                            child: Icon(Icons.drag_handle_rounded, size: 20),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }

  void _showQueue() {
    if (context.windowClass == WindowClass.expanded) {
      showRightPanel<void>(
        context: context,
        title: '播放队列',
        body: _buildQueuePanel,
      );
      return;
    }
    showAppModal<void>(
      context: context,
      title: '播放队列',
      isScrollControlled: true,
      body: (ctx) => SizedBox(height: 460, child: _buildQueuePanel(ctx)),
    );
  }
}

/// 播放模式切换按钮（列表循环 / 单曲循环 / 顺序播放）。
class _PlayModeButton extends ConsumerWidget {
  const _PlayModeButton({required this.mode});

  final PlayMode mode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      iconSize: 24,
      color: Colors.white70,
      onPressed: () => ref.read(playModeProvider.notifier).cycle(),
      icon: Icon(switch (mode) {
        PlayMode.listLoop => Icons.repeat_rounded,
        PlayMode.singleLoop => Icons.repeat_one_rounded,
        PlayMode.sequential => Icons.trending_flat_rounded,
      }),
    );
  }
}

/// 播放/暂停按钮：点击后立即按用户意图显示，等播放器真实状态追上再交还。
class _PlayPauseButton extends ConsumerWidget {
  const _PlayPauseButton({required this.player});

  final AudioPlayerService player;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final intent = ref.watch(playbackIntentProvider);
    return StreamBuilder<bool>(
      stream: player.playingStream,
      initialData: player.playing,
      builder: (context, snap) {
        final playing = intent ?? (snap.data ?? false);
        return IconButton(
          iconSize: 60,
          color: Colors.white,
          onPressed: () => ref.read(playerActionsProvider).togglePlay(),
          // 播放/暂停切换时缩放过渡,替代生硬跳变。
          icon: AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            transitionBuilder: (child, animation) =>
                ScaleTransition(scale: animation, child: child),
            child: Icon(
              playing
                  ? Icons.pause_circle_filled_rounded
                  : Icons.play_circle_fill_rounded,
              key: ValueKey(playing),
            ),
          ),
        );
      },
    );
  }
}

/// 封面主图:圆角 + 阴影,空封面时用主题色渐变占位。
class _CoverArt extends StatelessWidget {
  const _CoverArt({super.key, required this.artwork});

  final String artwork;

  @override
  Widget build(BuildContext context) {
    final radius = AppRadius.floatingBorder;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: const [
          BoxShadow(
            color: AppOverlay.coverShadow,
            blurRadius: 24,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: !isRemoteHttpUrl(artwork)
            ? const _CoverPlaceholder()
            : Image.network(
                cachedArtworkUrl(artwork),
                fit: BoxFit.cover,
                errorBuilder: (context, error, stack) =>
                    const _CoverPlaceholder(),
              ),
      ),
    );
  }
}

/// 封面占位:主题色渐变(跟随设置里的主题色,不再写死品牌色)。
class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.primary.withValues(alpha: 0.25),
            scheme.primary,
            scheme.primary.withValues(alpha: 0.15),
          ],
        ),
      ),
      child: const Center(
        child: Icon(Icons.music_note_rounded, color: Colors.white24, size: 64),
      ),
    );
  }
}

/// 背景:封面放大 + 强模糊 + 暗化。
class _BlurredBackdrop extends StatelessWidget {
  const _BlurredBackdrop({required this.artwork});

  final String artwork;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (!isRemoteHttpUrl(artwork))
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [scheme.primary.withValues(alpha: 0.2), Colors.black],
              ),
            ),
          )
        else
          ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 40, sigmaY: 40),
            child: Image.network(
              cachedArtworkUrl(artwork),
              fit: BoxFit.cover,
              // 背景被 40px 模糊，没必要按原图解码。
              cacheWidth: 240,
              errorBuilder: (context, error, stack) =>
                  const ColoredBox(color: Colors.black),
            ),
          ),
        const ColoredBox(color: AppOverlay.scrim),
      ],
    );
  }
}

/// 歌词滚动视图:整首歌词连续滚动,当前行始终停在中间并放大高亮。
class _LyricScrollView extends ConsumerStatefulWidget {
  const _LyricScrollView({
    required this.positionStream,
    required this.onSeek,
    this.scrollable = false,
  });

  final Stream<Duration> positionStream;

  /// 点击某行歌词时跳转到该行时间点（桌面端无手势拖动也能定位）。
  final void Function(Duration) onSeek;

  /// 是否接受用户的竖向拖拽。
  ///
  /// 封面可见时歌词区只有几行、本来就不需要手动滚动，但 ListView 仍会
  /// 吞掉竖动手势，导致外层「下拉关闭播放页」失效。此时关掉滚动，
  /// 手势直接穿透给外层。点封面进入歌词全屏后才打开。
  final bool scrollable;

  @override
  ConsumerState<_LyricScrollView> createState() => _LyricScrollViewState();
}

class _LyricScrollViewState extends ConsumerState<_LyricScrollView> {
  /// 单行歌词高度；带翻译时改为两行高度。
  static const double _lineHeight = 34;
  static const double _translatedLineHeight = 48;

  /// 当前列表实际使用的行高（有翻译时更高）。
  double _rowHeight = _lineHeight;

  final ScrollController _controller = ScrollController();
  int _lastActive = -1;

  /// 是否已完成首次定位。
  ///
  /// 进入播放页时可能已经播到中途（如暂停后再进来）：首次定位必须直接
  /// 跳到位，不能停在开头，也不该看到一长段滚动动画。
  bool _positioned = false;

  /// 用户手动拖动歌词后暂停自动滚动的时间点(4 秒后恢复)。
  DateTime? _autoPauseUntil;

  bool get _autoPaused =>
      _autoPauseUntil != null && DateTime.now().isBefore(_autoPauseUntil!);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 用户拖动时暂停自动回中,避免和手指抢滚动。
  bool _onScroll(ScrollNotification notification) {
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _autoPauseUntil = DateTime.now().add(const Duration(seconds: 4));
    }
    return false;
  }

  /// 让第 [active] 行停在视口中间（列表上下留白 = 半个视口）。
  void _scrollToActive(int active) {
    if (active < 0) return;
    final first = !_positioned;
    if (!first && active == _lastActive) return;
    // 首次定位无条件执行：之前在 hasClients 之前调用时被丢弃的定位要补上。
    if (!first && _autoPaused) return;
    _lastActive = active;
    // 等本次布局完成后再滚动，否则拿不到正确的滚动范围。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_controller.hasClients) {
        // 首帧还没挂上 controller：保持未定位，等下一个位置事件重试。
        if (first) _lastActive = -1;
        return;
      }
      _positioned = true;
      final target = (active * _rowHeight).clamp(
        0.0,
        _controller.position.maxScrollExtent,
      );
      if (first) {
        // 进入页面直接落位到当前行，不要从头滚一遍。
        _controller.jumpTo(target);
        return;
      }
      _controller.animateTo(
        target,
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final asyncLyrics = ref.watch(lyricLinesProvider);
    return asyncLyrics.when(
      // 加载中留空即可：歌词区本来就居中对齐，突然冒出一个转圈的圆圈
      // 比什么都不显示更打断注意力，而且通常几百毫秒就过去了。
      loading: () => const SizedBox.shrink(),
      error: (e, s) => const Center(
        child: Text('歌词加载失败', style: TextStyle(color: Colors.white38)),
      ),
      data: (lines) {
        if (lines.isEmpty) {
          return const Center(
            child: Text('暂无歌词', style: TextStyle(color: Colors.white38)),
          );
        }
        final hasTranslation = lines.any(
          (l) => l.translation != null && l.translation!.isNotEmpty,
        );
        _rowHeight = hasTranslation ? _translatedLineHeight : _lineHeight;
        return StreamBuilder<Duration>(
          stream: widget.positionStream,
          builder: (context, snap) {
            final pos = snap.data ?? Duration.zero;
            final active = LrcParser.activeIndex(lines, pos);
            _scrollToActive(active);
            return LayoutBuilder(
              builder: (context, constraints) {
                final pad = math.max(
                  0.0,
                  (constraints.maxHeight - _rowHeight) / 2,
                );
                return NotificationListener<ScrollNotification>(
                  onNotification: _onScroll,
                  child: ListView.builder(
                    controller: _controller,
                    // 不可滚动时（封面可见）不接竖动手势：ListView 会把手势
                    // 让给外层，「下拉关闭播放页」才生效。点击歌词行仍然有效。
                    physics: widget.scrollable
                        ? const ClampingScrollPhysics()
                        : const NeverScrollableScrollPhysics(),
                    padding: EdgeInsets.symmetric(vertical: pad),
                    itemExtent: _rowHeight,
                    itemCount: lines.length,
                    itemBuilder: (context, i) {
                      final isActive = i == active;
                      final line = lines[i];
                      final translation = line.translation;
                      final hasTrans =
                          translation != null && translation.isNotEmpty;
                      return Center(
                        child: AnimatedDefaultTextStyle(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                          style:
                              (Theme.of(context).textTheme.bodyMedium ??
                                      const TextStyle())
                                  .copyWith(
                                    fontSize: isActive ? 20 : 15,
                                    fontWeight: isActive
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                    color: isActive
                                        ? Colors.white
                                        : Colors.white54,
                                  ),
                          child: InkWell(
                            // 点击歌词跳转到对应时间。
                            onTap: () => widget.onSeek(line.time),
                            borderRadius: BorderRadius.circular(6),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    line.text.isEmpty ? '♪' : line.text,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                  ),
                                  if (hasTrans)
                                    Text(
                                      translation,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w400,
                                        color: isActive
                                            ? Colors.white70
                                            : Colors.white38,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            );
          },
        );
      },
    );
  }
}

/// 收藏按钮：切换当前曲目的收藏状态，实心/空心红心反馈。
class _FavoriteButton extends ConsumerWidget {
  const _FavoriteButton({required this.item});

  final Track item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favorites = ref.watch(favoritesProvider);
    final isFav =
        favorites.value != null &&
        ref.read(favoritesProvider.notifier).contains(item);
    return IconButton(
      tooltip: isFav ? '取消收藏' : '收藏',
      icon: Icon(
        isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: isFav ? Colors.redAccent : Colors.white,
        size: 26,
      ),
      onPressed: () async {
        final nowFav = await ref.read(favoritesProvider.notifier).toggle(item);
        if (context.mounted) {
          TopToast.show(nowFav ? '已收藏' : '已取消收藏');
        }
      },
    );
  }
}

/// 进度条 + 时间标签 + 中间说明文案(如音质/格式)。
class _ProgressBar extends StatelessWidget {
  const _ProgressBar({
    required this.playerPosition,
    required this.playerDuration,
    required this.onSeek,
    required this.dragValue,
    required this.onDrag,
    this.centerText,
    this.fallbackDuration = Duration.zero,
  });

  final Stream<Duration> playerPosition;
  final Stream<Duration> playerDuration;
  final void Function(Duration) onSeek;
  final double? dragValue;
  final void Function(double?) onDrag;
  final String? centerText;

  /// 流尚未发射时的兜底时长（来自媒体元信息），避免总时长一直显示 0。
  final Duration fallbackDuration;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration>(
      stream: playerPosition,
      builder: (context, posSnap) {
        return StreamBuilder<Duration>(
          stream: playerDuration,
          builder: (context, durSnap) {
            final position = posSnap.data ?? Duration.zero;
            var duration = durSnap.data ?? Duration.zero;
            if (duration <= Duration.zero) duration = fallbackDuration;
            final total = duration.inMilliseconds.toDouble();
            final max = total <= 0 ? 1.0 : total;
            final value =
                dragValue ?? position.inMilliseconds.toDouble().clamp(0, max);
            final current = dragValue == null
                ? position
                : Duration(milliseconds: dragValue!.round());
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    // 只留滑块本身必需的高度，去掉默认上下各 24 的触控留白，
                    // 让进度条与相邻行的间距和歌名行保持一致。
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 6,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 14,
                    ),
                    thumbColor: Colors.white,
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white24,
                    overlayColor: Colors.white24,
                  ),
                  child: Slider(
                    value: value,
                    max: max,
                    onChanged: total <= 0 ? null : (v) => onDrag(v),
                    onChangeEnd: total <= 0
                        ? null
                        : (v) {
                            onSeek(Duration(milliseconds: v.round()));
                            onDrag(null);
                          },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Row(
                    children: [
                      Text(
                        formatDuration(current),
                        style: const TextStyle(
                          fontSize: AppText.compact,
                          color: Colors.white70,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          centerText ?? '',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: AppText.compact,
                            color: Colors.white54,
                          ),
                        ),
                      ),
                      Text(
                        formatDuration(duration),
                        style: const TextStyle(
                          fontSize: AppText.compact,
                          color: Colors.white70,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
