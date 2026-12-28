import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/settings_store.dart';
import '../../../shared/ui/motion.dart';
import '../../../shared/ui/tokens.dart';
import '../data/audio_player_service.dart';

/// 贴着按钮向上弹的浮层（音量 / 倍速）。
///
/// **必须放在页面的 Stack 里当普通子节点**，不要塞进 [OverlayEntry]：
/// 播放页路由是 `maintainState: true`，浮层挂到 [Overlay.of] 上时，播放页被
/// 盖住的瞬间 OverlayEntry 内部的 `scheduleLayoutCallback` 会撞上
/// `debugNeedsLayout` 断言（rendering/object.dart 里明确写了这是
/// 「obstructed OverlayEntries with maintainState」的场景）。放在页面自己的
/// Stack 里，路由被遮挡时整棵子树一起暂停，不会触发断言。
///
/// 位置由按钮上的 [LayerLink] 决定：面板底边贴在按钮上方。
class PopoverLayer extends StatefulWidget {
  const PopoverLayer({
    super.key,
    required this.link,
    required this.onDismiss,
    required this.child,
  });

  final LayerLink link;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<PopoverLayer> createState() => _PopoverLayerState();
}

class _PopoverLayerState extends State<PopoverLayer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.quick,
  );

  late final CurvedAnimation _curve = CurvedAnimation(
    parent: _controller,
    curve: AppMotion.standardCurve,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 系统开启「减少动画」时停在静止终态，不播放淡入缩放。
    if (AppMotion.reduced(context)) {
      _controller.value = 1;
    } else if (_controller.value == 0 && !_controller.isAnimating) {
      _controller.forward();
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // fit: expand 让这一层真正铺满父级 Stack：遮罩才能接住「面板外」的点击。
    //
    // 注意 follower 必须用 Positioned 包住：Stack 的非 positioned 子节点在
    // expand 下会被撑满，面板尺寸（SizedBox 之类）会被忽略，整块铺满屏。
    // 用 Positioned 后它按内容大小布局，再由 LayerLink 摆到按钮上方。
    return Stack(
      fit: StackFit.expand,
      children: [
        // 透明遮罩：接住面板外的点击，顺手关掉浮层。
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: widget.onDismiss,
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: widget.link,
            targetAnchor: Alignment.topCenter,
            followerAnchor: Alignment.bottomCenter,
            offset: const Offset(0, -AppSpacing.sm),
            // Material 提供文字与 InkWell 需要的祖先，同时不画任何背景。
            child: FadeTransition(
              opacity: _curve,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.94, end: 1).animate(_curve),
                alignment: Alignment.bottomCenter,
                child: Material(
                  type: MaterialType.transparency,
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 音量面板的数据来源。
///
/// 面板只关心「当前音量、改音量、切静音」，不关心底下是 libmpv 还是别的
/// 实现。抽成这组回调是为了让它能被独立渲染与测试，不必构造整个
/// [AudioPlayerService]（那个会拉起真实的 mpv 引擎）。
class VolumePopoverSource {
  const VolumePopoverSource({
    required this.volumeStream,
    required this.initialVolume,
    required this.onChanged,
    required this.onToggleMute,
  });

  final Stream<double> volumeStream;
  final double initialVolume;
  final Future<void> Function(double volume) onChanged;
  final Future<void> Function() onToggleMute;
}

/// 竖排音量面板（截图二）：一条竖直滑块 + 数值 + 喇叭按钮。
///
/// 数值和喇叭都在同一列里，不额外加标题——面板本来就窄，多一行标题会把
/// 高度撑得离按钮太远。
class VolumePopover extends ConsumerStatefulWidget {
  const VolumePopover({super.key, required this.source});

  final VolumePopoverSource source;

  @override
  ConsumerState<VolumePopover> createState() => _VolumePopoverState();
}

class _VolumePopoverState extends ConsumerState<VolumePopover> {
  /// 面板内拖动时跟手的临时值；为 null 表示没在拖。
  ///
  /// 不直接用引擎回读值：setVolume 是异步的，拖动时若读回落后一帧，
  /// 滑块会抖。松手后回到引擎值。
  double? _dragValue;

  Future<void> _commit(double value) async {
    await widget.source.onChanged(value);
    await ref.read(settingsStoreProvider).patch({'volume': value});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<double>(
      stream: widget.source.volumeStream,
      initialData: widget.source.initialVolume,
      builder: (context, snap) {
        final volume = (_dragValue ?? (snap.data ?? 100.0)).clamp(0.0, 100.0);
        return Container(
          // 宽度要能放下「三位数数值 + 静音按钮」同一行：16 内边距 + 28 数值 + 44 按钮。
          width: 88,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.md,
          ),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: AppRadius.floatingBorder,
            boxShadow: AppElevation.floating,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                // 竖向滑块 140 → 96：面板总高约 160，不再显得又细又高。
                height: 96,
                child: RotatedBox(
                  // 竖直滑块：把横向 Slider 转 90°，比手搓手势更省事也更跟手。
                  // 旋转后可用宽度来自外层高度（96），Slider 会撑满该轴。
                  quarterTurns: 3,
                  child: SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 4,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 7,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 14,
                      ),
                      activeTrackColor: scheme.primary,
                      inactiveTrackColor: scheme.primary.withValues(
                        alpha: 0.18,
                      ),
                      thumbColor: AppOverlay.onMediaHigh,
                      overlayColor: scheme.primary.withValues(alpha: 0.12),
                    ),
                    child: Slider(
                      value: volume,
                      max: 100,
                      // RotatedBox 旋转后，向子节点的约束在竖直方向上是
                      // 96-2*12 的可用空间；横向宽度由父级收紧。
                      onChanged: (v) => setState(() => _dragValue = v),
                      onChangeEnd: (v) {
                        setState(() => _dragValue = null);
                        _commit(v);
                      },
                    ),
                  ),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${volume.round()}',
                    style: TextStyle(
                      fontSize: AppText.rowTitle,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  const Spacer(),
                  // 不要给这个按钮加 tooltip：面板挂在 [CompositedTransformFollower]
                  // 上，Tooltip 的 OverlayPortal 在布局期要算穿过 RenderFollowerLayer
                  // 的变换，算不出来会抛「paint transform cannot be reliably computed」
                  // 并连带撞上 `debugNeedsLayout` 断言。无障碍文案改由 Icon 的
                  // semanticLabel 提供。
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 40,
                      height: 40,
                    ),
                    color: scheme.primary,
                    onPressed: () async {
                      await widget.source.onToggleMute();
                      if (!mounted) return;
                      ref.read(settingsStoreProvider).patch({'volume': volume});
                    },
                    icon: Icon(
                      volume <= 0
                          ? Icons.volume_off_rounded
                          : volume < 50
                          ? Icons.volume_down_rounded
                          : Icons.volume_up_rounded,
                      size: 20,
                      semanticLabel: volume <= 0 ? '取消静音' : '静音',
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 倍速面板的数据来源（与 [VolumePopoverSource] 同理，便于独立测试）。
class SpeedPopoverSource {
  const SpeedPopoverSource({
    required this.speedStream,
    required this.initialSpeed,
    required this.onChanged,
  });

  final Stream<double> speedStream;
  final double initialSpeed;
  final Future<void> Function(double speed) onChanged;
}

/// 倍速播放面板（截图三）：数值标题 + 横向滑块 + 常用档位。
///
/// 滑块范围与引擎一致（0.1–5.0，见 [AudioPlayerService.minSpeed]）：滑块能
/// 拨到的值就是 mpv 真正会接受的值，不存在「拨过去了却被夹回来」的档位。
/// 用横排是为了放在控制行上方时不至于太高。
class SpeedPopover extends ConsumerStatefulWidget {
  const SpeedPopover({super.key, required this.source});

  final SpeedPopoverSource source;

  /// 滑块范围与档位。0.1x 与 5x 对齐截图；档位取常用值。
  static const double minSpeed = AudioPlayerService.minSpeed;
  static const double maxSpeed = AudioPlayerService.maxSpeed;
  static const List<double> presets = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  @override
  ConsumerState<SpeedPopover> createState() => _SpeedPopoverState();
}

class _SpeedPopoverState extends ConsumerState<SpeedPopover> {
  double? _dragValue;

  Future<void> _commit(double value) async {
    await widget.source.onChanged(value);
    await ref.read(settingsStoreProvider).patch({'speed': value});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return StreamBuilder<double>(
      stream: widget.source.speedStream,
      initialData: widget.source.initialSpeed,
      builder: (context, snap) {
        final actual = snap.data ?? widget.source.initialSpeed;
        final shown = (_dragValue ?? actual).clamp(
          SpeedPopover.minSpeed,
          SpeedPopover.maxSpeed,
        );
        return Container(
          width: 420,
          padding: const EdgeInsets.all(AppSpacing.lg),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: AppRadius.floatingBorder,
            boxShadow: AppElevation.floating,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    '倍速播放',
                    style: TextStyle(
                      fontSize: AppText.rowTitle,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                  const Spacer(),
                  // 拖动时显示目标值，松手后自动回到引擎的真实速率。
                  Text(
                    '${shown.toStringAsFixed(1)}x',
                    style: TextStyle(
                      fontSize: AppText.rowTitle,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Row(
                children: [
                  Text(
                    SpeedPopover.minSpeed.toStringAsFixed(1),
                    style: TextStyle(
                      fontSize: AppText.compact,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 4,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 7,
                        ),
                        overlayShape: const RoundSliderOverlayShape(
                          overlayRadius: 14,
                        ),
                        activeTrackColor: scheme.primary,
                        inactiveTrackColor: scheme.primary.withValues(
                          alpha: 0.18,
                        ),
                        thumbColor: AppOverlay.onMediaHigh,
                        overlayColor: scheme.primary.withValues(alpha: 0.12),
                      ),
                      child: Slider(
                        value: shown,
                        min: SpeedPopover.minSpeed,
                        max: SpeedPopover.maxSpeed,
                        onChanged: (v) => setState(() => _dragValue = v),
                        onChangeEnd: (v) {
                          setState(() => _dragValue = null);
                          _commit(v);
                        },
                      ),
                    ),
                  ),
                  Text(
                    '${SpeedPopover.maxSpeed.toStringAsFixed(0)}x',
                    style: TextStyle(
                      fontSize: AppText.compact,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              // 7 个档位必须排在一行：用 Row + 等分 Expanded 而不是 Wrap，
              // Wrap 在面板宽度下会把 3.0x 挤到第二行，看起来像漏了。
              Row(
                children: [
                  for (var i = 0; i < SpeedPopover.presets.length; i++) ...[
                    if (i > 0) const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: _SpeedPresetChip(
                        speed: SpeedPopover.presets[i],
                        selected:
                            (actual - SpeedPopover.presets[i]).abs() < 0.001,
                        onTap: () {
                          HapticFeedback.selectionClick();
                          setState(() => _dragValue = null);
                          _commit(SpeedPopover.presets[i]);
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 倍速档位按钮：选中时用主题色浅底 + 主题色文字。
class _SpeedPresetChip extends StatelessWidget {
  const _SpeedPresetChip({
    required this.speed,
    required this.selected,
    required this.onTap,
  });

  final double speed;
  final bool selected;
  final VoidCallback onTap;

  String get _label {
    // 统一两位小数后去掉多余的尾零：1.00→1.0、0.50→0.5、0.75 与 1.25 原样。
    // 不能用 `speed == speed.roundToDouble()` 判断整数：0.5 的 round 是
    // 1.0，会被误判成整数而显示成 0.50x。
    final text = speed.toStringAsFixed(2);
    final trimmed = text.endsWith('0')
        ? text.substring(0, text.length - 1)
        : text;
    return '${trimmed}x';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      mouseCursor: AppInteraction.clickCursor,
      borderRadius: AppRadius.badgeBorder,
      onTap: onTap,
      child: Container(
        // 档位等分一行：横向内边距只留 2，靠居中而非 padding 撑开。
        padding: const EdgeInsets.symmetric(
          horizontal: 2,
          vertical: AppSpacing.sm,
        ),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primary.withValues(alpha: 0.14)
              : scheme.surfaceContainerHigh,
          borderRadius: AppRadius.badgeBorder,
        ),
        child: Text(
          _label,
          textAlign: TextAlign.center,
          maxLines: 1,
          style: TextStyle(
            fontSize: AppText.rowSubtitle,
            fontWeight: FontWeight.w600,
            color: selected ? scheme.primary : scheme.onSurface,
          ),
        ),
      ),
    );
  }
}
