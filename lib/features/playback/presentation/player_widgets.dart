/// 播放页的共用小控件。
///
/// 从 `player_screen.dart` 拆出：这些控件在桌面布局和移动布局里各用一次，
/// 只依赖宿主模型与流，不持有页面状态。
library;

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/media/media_contract.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/ui/duration_fmt.dart';
import '../../../shared/ui/motion.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
import '../../../shared/widgets/retryable_network_image.dart';
import '../../../shared/widgets/selection_sheet.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../application/player_actions.dart';
import '../domain/playback_output.dart';
import '../domain/play_mode.dart';
import 'playback_providers.dart';

/// 播放模式切换按钮：只显示图标，鼠标移入时用 tooltip 显示当前模式。
///
/// 与「定时关闭」按钮同一套表现——控制行上按钮已经不少，常驻文字会把
/// 一行撑得过满；模式名只在需要确认时出现即可。点击仍循环切换。
class PlayModeButton extends ConsumerWidget {
  const PlayModeButton({super.key, required this.mode});

  final PlayMode mode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      iconSize: 24,
      color: AppOverlay.onMediaMedium,
      tooltip: mode.label,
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
///
/// 加载态取自**播放器的真实状态**（mpv 的 `buffering`），不是点击时人为标记：
/// 取链中、open 之后等首帧，mpv 都报 buffering=true，出声后自动转 false。
/// 另外取链阶段（代理还没把地址给引擎）引擎本身不缓冲，所以两处都要看：
/// 代理明确在取链时同样显示环形进度。
class PlayPauseButton extends ConsumerWidget {
  const PlayPauseButton({super.key, required this.player});

  final PlaybackOutput player;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final intent = ref.watch(playbackIntentProvider);
    final stage = ref.watch(playbackStageProvider);
    return StreamBuilder<bool>(
      stream: player.bufferingStream,
      initialData: player.buffering,
      builder: (context, bufferSnap) {
        final buffering = bufferSnap.data ?? false;
        // 引擎在缓冲，或取链流程仍在进行（此时引擎里还没有新媒体）。
        final loading = buffering || stage.isBusy;
        return StreamBuilder<bool>(
          stream: player.playingStream,
          initialData: player.playing,
          builder: (context, snap) {
            final playing = intent ?? (snap.data ?? false);
            return IconButton(
              iconSize: 60,
              color: AppOverlay.onMediaHigh,
              tooltip: playing ? '暂停' : '播放',
              onPressed: () => ref.read(playerActionsProvider).togglePlay(),
              // 三种状态放在同一个 AnimatedSwitcher 里：加载中 / 播放 / 暂停
              // 切换都是缩放过渡，不会硬跳。
              icon: AnimatedSwitcher(
                duration: AppMotion.of(context, AppMotion.quick),
                transitionBuilder: (child, animation) =>
                    ScaleTransition(scale: animation, child: child),
                child: loading
                    ? const _PlayPauseLoading(key: ValueKey('loading'))
                    : Icon(
                        playing
                            ? Icons.pause_circle_filled_rounded
                            : Icons.play_circle_fill_rounded,
                        key: ValueKey(playing),
                      ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 加载中的播放/暂停按钮：保留与 play/pause 图标一致的实心圆底。
///
/// 正常态用的 `play_circle_fill_rounded` 自带 60 尺寸的实心圆，加载态如果
/// 只剩一个裸的环形进度，圆底会凭空消失，切换时很突兀。这里用 60 外轮廓
/// + 50 直径的实心圆（对齐图标内圆大小）+ 26 的环形进度（暗色，像图标
/// 被镂空的三角），三种状态外形一致。
class _PlayPauseLoading extends StatelessWidget {
  const _PlayPauseLoading({super.key});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 60,
      height: 60,
      child: Center(
        child: Container(
          width: 50,
          height: 50,
          decoration: const BoxDecoration(
            color: AppOverlay.onMediaHigh,
            shape: BoxShape.circle,
          ),
          child: const Center(
            child: SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(
                strokeWidth: 2.4,
                valueColor: AlwaysStoppedAnimation(AppOverlay.scrim),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 收藏按钮：切换当前曲目的收藏状态，实心/空心红心反馈。
class FavoriteButton extends ConsumerWidget {
  const FavoriteButton({super.key, required this.item});

  final Track item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favorites = ref.watch(favoritesProvider);
    final isFav =
        favorites.value != null &&
        ref.read(favoritesProvider.notifier).contains(item);
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: isFav ? '取消收藏' : '收藏',
      icon: Icon(
        isFav ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        color: isFav ? scheme.primary : AppOverlay.onMediaHigh,
        size: 26,
      ),
      onPressed: () async {
        final nowFav = await ref.read(favoritesProvider.notifier).toggle(item);
        if (context.mounted) {
          TopToast.success(nowFav ? '已收藏' : '已取消收藏');
        }
      },
    );
  }
}

/// 封面主图:圆角 + 阴影,空封面时用主题色渐变占位。
class CoverArt extends StatelessWidget {
  const CoverArt({super.key, required this.artwork});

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
            : RetryableNetworkImage(
                url: artwork,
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
        child: Icon(
          Icons.music_note_rounded,
          color: AppOverlay.onMediaDisabled,
          size: 64,
        ),
      ),
    );
  }
}

/// 背景:封面放大 + 强模糊 + 暗化。
///
/// 播放页背景模糊是规范 §7.7 登记的固定例外，必须且只能通过这个共享组件
/// 使用（页面不得自行 `ImageFiltered` / `BackdropFilter`）。
class BlurredBackdrop extends StatelessWidget {
  const BlurredBackdrop({super.key, required this.artwork});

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
            child: RetryableNetworkImage(
              url: artwork,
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

/// 进度条 + 时间标签 + 中间说明文案(如音质/格式)。
class PlayerProgressBar extends StatelessWidget {
  const PlayerProgressBar({
    super.key,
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
                    thumbColor: AppOverlay.onMediaHigh,
                    activeTrackColor: AppOverlay.onMediaHigh,
                    inactiveTrackColor: AppOverlay.onMediaDisabled,
                    overlayColor: AppOverlay.onMediaDisabled,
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
                          color: AppOverlay.onMediaMedium,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          centerText ?? '',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: AppText.compact,
                            color: AppOverlay.onMediaLow,
                          ),
                        ),
                      ),
                      Text(
                        formatDuration(duration),
                        style: const TextStyle(
                          fontSize: AppText.compact,
                          color: AppOverlay.onMediaMedium,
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

/// 来源插件是否提供评论能力（决定播放页是否显示评论入口）。
bool canShowComments(WidgetRef ref, Track item) {
  final ownerId = item.pluginId;
  if (ownerId == null) return false;
  final repo = ref.watch(pluginRepositoryProvider).value;
  final plugin = repo?.plugins.where((p) => p.id == ownerId).firstOrNull;
  return plugin?.supportedMethods.contains('getMusicComments') ?? false;
}

/// 来源在 UI 上的展示名：优先音源 key（插件不内置平台映射，显示 key 原文），
/// 没有 key 时退回插件展示名，插件未找到才退回插件 id。
String _sourceLabel(WidgetRef ref, TrackSource? source) {
  if (source == null) return '未知来源';
  if (source.pluginId == kLocalPluginId) return '本地音乐库';
  if (source.isFileSource) return '文件源';
  final key = source.sourceKey;
  if (key != null && key.isNotEmpty) return key;
  final pluginId = source.pluginId;
  if (pluginId == null || pluginId.isEmpty) return '未知来源';
  final plugins = ref.read(pluginRepositoryProvider).value?.plugins ?? const [];
  final plugin = plugins.where((p) => p.id == pluginId).firstOrNull;
  return plugin?.displayName ?? pluginId;
}

/// 可切换的远端播放来源：本地音乐库与文件源来源不是「另一个音源」，不能
/// 拿来切换首选来源（会把本地路径置顶并改变 `Track.identity`），这里排除。
List<TrackSource> _switchableSources(Track track) => [
  for (final source in track.trackSources)
    if (source.pluginId != kLocalPluginId && !source.isFileSource) source,
];

/// 右上角「更多」：从底部弹出的操作面板。
///
/// 低频操作（刷新链接、音量）集中在这里，歌名行与控制行只留高频入口。
void showMoreSheet(
  BuildContext context,
  WidgetRef ref, {
  required PlaybackOutput player,
  required PlaybackStage stage,
  Track? nowPlaying,
}) {
  final current = nowPlaying;
  showAppModal<void>(
    context: context,
    title: '更多',
    // 矮屏（横屏 / 360dp 宽）下内嵌音量卡片后可能超出屏幕：
    // 按比例封顶并统一包滚动视口。
    scrollable: true,
    maxHeightFactor: AppLayout.mobileSheetMaxHeightFactor,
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
        if (ref.read(remoteCastPickerProvider) != null)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.cast_rounded),
            title: Text(player.isRemote ? '停止投送' : '投送到设备'),
            subtitle: Text(
              player.isRemote
                  ? '正在 ${player.remoteName ?? '远端设备'} 播放'
                  : '投送到局域网内的 DLNA 音箱或电视',
            ),
            onTap: () async {
              final picker = ref.read(remoteCastPickerProvider);
              if (player.isRemote) {
                Navigator.pop(ctx);
                await ref.read(playerActionsProvider).stopRemoteCast();
                return;
              }
              Navigator.pop(ctx);
              if (picker != null) await picker(context);
            },
          ),
        // 音量直接内嵌在「更多」面板里：不再关面板再弹第二个弹层，
        // 也避免两段动画连播时闪一下。
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(
                  left: AppSpacing.xs,
                  bottom: AppSpacing.xs,
                ),
                child: Text(
                  '音量',
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              _VolumeCard(player: player),
            ],
          ),
        ),
        // 同一首歌有多个远端来源时才出现。来源由本地媒体库记录，切换会重播。
        if (current != null && _switchableSources(current).length > 1)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.swap_horiz_rounded),
            title: const Text('切换播放来源'),
            subtitle: Text('当前：${_sourceLabel(ref, current.primarySource)}'),
            onTap: () async {
              final track = current;
              Navigator.pop(ctx);
              final picked = await showSelectionSheet<String>(
                context: context,
                title: '播放来源',
                current: track.identity,
                options: [
                  for (final source in _switchableSources(track))
                    SelectionOption(
                      value: source.identity,
                      label: _sourceLabel(ref, source),
                    ),
                ],
              );
              if (picked == null) return;
              await ref.read(playerActionsProvider).switchSource(track, picked);
            },
          ),
      ],
    ),
    actions: (ctx) => [
      TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
    ],
  );
}

/// 音量卡片：静音按钮 + 滑杆 + 百分比数值。
///
/// 内嵌在移动端「更多」面板里（桌面端用 [VolumePopover] 浮层）。
/// 高度紧凑，只有一行，不再单独弹一个底部 sheet。
class _VolumeCard extends ConsumerWidget {
  const _VolumeCard({required this.player});

  final PlaybackOutput player;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<double>(
      stream: player.volumeStream,
      initialData: player.volume,
      builder: (context, snap) {
        final vol = (snap.data ?? 100.0).clamp(0.0, 100.0).toDouble();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: AppRadius.cardBorder,
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: vol <= 0 ? '取消静音' : '静音',
                onPressed: player.toggleMute,
                icon: Icon(
                  vol <= 0
                      ? Icons.volume_off_rounded
                      : vol < 50
                      ? Icons.volume_down_rounded
                      : Icons.volume_up_rounded,
                ),
              ),
              Expanded(
                child: Slider(
                  value: vol,
                  max: 100,
                  onChanged: (v) => player.setVolume(v),
                  onChangeEnd: (v) {
                    unawaited(player.setVolume(v));
                    ref.read(settingsStoreProvider).patch({'volume': v});
                  },
                ),
              ),
              SizedBox(
                width: 44,
                child: Text(
                  '${vol.round()}%',
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
