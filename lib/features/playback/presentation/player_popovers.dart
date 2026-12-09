import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/settings_store.dart';
import '../../../shared/ui/tokens.dart';
import '../data/audio_player_service.dart';

/// 贴着按钮向上弹的浮层（音量 / 倍速）。
///
/// 播放页里的这两个旋钮是「临时看一眼、拨一下」的操作，走 showAppModal
/// 会从底部升起一个占满注意力的面板，还要再点一次关闭。这里改用锚定浮层：
/// 出现在按钮正上方，点面板外任意位置即关闭。
class AnchoredPopover extends StatefulWidget {
  const AnchoredPopover({
    super.key,
    required this.link,
    required this.onDismiss,
    required this.child,
  });

  /// 锚点：一般挂在触发按钮的 [CompositedTransformTarget] 上。
  final LayerLink link;

  /// 点击面板外时调用（由调用方移除 OverlayEntry）。
  final VoidCallback onDismiss;

  final Widget child;

  @override
  State<AnchoredPopover> createState() => _AnchoredPopoverState();
}

class _AnchoredPopoverState extends State<AnchoredPopover>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 140),
  )..forward();

  late final CurvedAnimation _curve = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        // 透明遮罩：接住面板外的点击，顺手关掉浮层。
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: widget.onDismiss,
          ),
        ),
        CompositedTransformFollower(
          link: widget.link,
          // 面板底边贴在按钮上方一点。
          targetAnchor: Alignment.topCenter,
          followerAnchor: Alignment.bottomCenter,
          offset: const Offset(0, -AppSpacing.sm),
          child: FadeTransition(
            opacity: _curve,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.94, end: 1).animate(_curve),
              alignment: Alignment.bottomCenter,
              child: Material(color: Colors.transparent, child: widget.child),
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
          width: 84,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.md,
          ),
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: AppRadius.floatingBorder,
            boxShadow: const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 24,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: 140,
                child: RotatedBox(
                  // 竖直滑块：把横向 Slider 转 90°，比手搓手势更省事也更跟手。
                  // 旋转后可用宽度来自外层高度（140），Slider 会撑满该轴。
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
                      thumbColor: Colors.white,
                      overlayColor: scheme.primary.withValues(alpha: 0.12),
                    ),
                    child: Slider(
                      value: volume,
                      max: 100,
                      // RotatedBox 旋转后，向子节点的约束在竖直方向上是
                      // 140-2*12 的可用空间；横向宽度由父级收紧。
                      onChanged: (v) => setState(() => _dragValue = v),
                      onChangeEnd: (v) {
                        setState(() => _dragValue = null);
                        _commit(v);
                      },
                    ),
                  ),
                ),
              ),
              Text(
                '${volume.round()}',
                style: TextStyle(
                  fontSize: AppText.rowTitle,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: volume <= 0 ? '取消静音' : '静音',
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
                ),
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
            boxShadow: const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 24,
                offset: Offset(0, 8),
              ),
            ],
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
                        thumbColor: Colors.white,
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
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: [
                  for (final preset in SpeedPopover.presets)
                    _SpeedPresetChip(
                      speed: preset,
                      selected: (actual - preset).abs() < 0.001,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() => _dragValue = null);
                        _commit(preset);
                      },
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
      borderRadius: AppRadius.badgeBorder,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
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
