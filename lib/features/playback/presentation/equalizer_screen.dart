import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/section_header.dart';
import '../application/equalizer_controller.dart';
import '../../../shared/models/equalizer.dart';

/// 均衡器设置页。
///
/// 独立子页面而不是弹层：10 条竖向滑杆 + 预设 + 开关，远超「弹层最多 3 个
/// 输入控件」的界限（见 AGENTS.md 硬规则 5 与 docs/pitfalls.md）。
class EqualizerScreen extends ConsumerStatefulWidget {
  const EqualizerScreen({super.key});

  @override
  ConsumerState<EqualizerScreen> createState() => _EqualizerScreenState();
}

class _EqualizerScreenState extends ConsumerState<EqualizerScreen> {
  @override
  void initState() {
    super.initState();
    // 进入页面才探测：用户可能永远不打开这里，没必要在启动路径上动 mpv。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(equalizerControllerProvider.notifier).ensureProbed();
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(equalizerControllerProvider);
    final ctrl = ref.read(equalizerControllerProvider.notifier);

    return Scaffold(
      appBar: AppBar(
        title: const Text('均衡器'),
        actions: [
          TextButton(
            onPressed: state.supported ? () => ctrl.reset() : null,
            child: const Text('重置'),
          ),
        ],
      ),
      body: CenteredMaxWidth(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            if (state.probed && !state.supported) _UnsupportedBanner(state),
            if (state.applyFailed) const _ApplyFailedBanner(),
            _EnableSwitch(state: state, ctrl: ctrl),
            const SizedBox(height: AppSpacing.lg),
            // 频段在上、预设在下：调音时视线主要落在滑杆上，预设是「换一套」
            // 的辅助操作，放下面更顺手。
            const SectionHeader('频段'),
            _BandsPanel(state: state, ctrl: ctrl),
            const SizedBox(height: AppSpacing.md),
            _ClipWarning(state: state),
            const SizedBox(height: AppSpacing.lg),
            const SectionHeader('预设'),
            _PresetGrid(state: state, ctrl: ctrl),
          ],
        ),
      ),
    );
  }
}

class _UnsupportedBanner extends StatelessWidget {
  const _UnsupportedBanner(this.state);

  final EqualizerUiState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: AppRadius.cardBorder,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, color: scheme.onErrorContainer),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '当前设备的播放内核不支持均衡器，设置不会生效。'
              '${state.probeReason == null ? '' : '（${state.probeReason}）'}',
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: scheme.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ApplyFailedBanner extends StatelessWidget {
  const _ApplyFailedBanner();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: AppRadius.cardBorder,
      ),
      child: Text(
        '上一次调整未能写入播放内核，可能不会生效。',
        style: TextStyle(
          fontSize: AppText.rowSubtitle,
          color: scheme.onErrorContainer,
        ),
      ),
    );
  }
}

class _EnableSwitch extends StatelessWidget {
  const _EnableSwitch({required this.state, required this.ctrl});

  final EqualizerUiState state;
  final EqualizerController ctrl;

  @override
  Widget build(BuildContext context) {
    final disabled = state.probed && !state.supported;
    return Material(
      color: Theme.of(context).cardTheme.color,
      borderRadius: AppRadius.cardBorder,
      clipBehavior: Clip.antiAlias,
      child: SwitchListTile(
        value: state.enabled,
        onChanged: disabled ? null : ctrl.setEnabled,
        secondary: const Icon(Icons.graphic_eq_rounded),
        title: const Text('启用均衡器'),
        subtitle: Text(
          disabled ? '当前内核不支持' : '按下方频段调整音色',
          style: const TextStyle(fontSize: AppText.rowSubtitle),
        ),
      ),
    );
  }
}

/// 预设：按文字宽度自动排布的网格。
///
/// 不用固定列数：固定列数会让「平坦」这种两字预设和「低音增强」占同样宽的
/// 格子，短标签周围留一大片空白。这里先用 [TextPainter] 量出每个标签的实际
/// 宽度，取**最宽的那个**作为格子宽度（保证所有格子等宽、纵向对齐），再按
/// 可用宽度算出这一屏能放几列。窗口变宽 → 自动多排一列；字体放大 → 格子
/// 跟着变宽。
class _PresetGrid extends StatelessWidget {
  const _PresetGrid({required this.state, required this.ctrl});

  final EqualizerUiState state;
  final EqualizerController ctrl;

  /// 格子内左右内边距之和（与下面 Padding 的 horizontal 对应）。
  static const double _tilePaddingX = AppSpacing.md * 2;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final disabled = !state.supported;
    final presets = EqualizerPreset.values;

    final textStyle = TextStyle(
      fontSize: AppText.cardTitle,
      fontWeight: FontWeight.w600,
    );
    final textScaler = MediaQuery.textScalerOf(context);

    // 量出最宽的预设标签，作为统一格子宽度。
    var widest = 0.0;
    for (final p in presets) {
      final painter = TextPainter(
        text: TextSpan(text: p.label, style: textStyle),
        textDirection: TextDirection.ltr,
        textScaler: textScaler,
        maxLines: 1,
      )..layout();
      if (painter.width > widest) widest = painter.width;
      painter.dispose();
    }
    final tileWidth = widest + _tilePaddingX;

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth;
        // 按可用宽度能放几列；至少 1 列，避免除零或负数。
        final columns = math.max(
          1,
          ((available + AppSpacing.sm) / (tileWidth + AppSpacing.sm)).floor(),
        );
        // 用剩余空间把格子稍微拉宽一点，铺满整行，避免右侧留一条空隙。
        final gap = AppSpacing.sm;
        final stretched = (available - gap * (columns - 1)) / columns;

        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          itemCount: presets.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: gap,
            crossAxisSpacing: gap,
            mainAxisExtent: AppEqualizer.presetTileHeight,
          ),
          itemBuilder: (context, i) {
            final preset = presets[i];
            final selected = state.preset == preset;
            return SizedBox(
              width: stretched,
              child: Material(
                color: selected
                    ? scheme.primary
                    : scheme.surfaceContainerHighest,
                borderRadius: AppRadius.cardBorder,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: disabled ? null : () => ctrl.applyPreset(preset),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                      ),
                      child: Text(
                        preset.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: textStyle.copyWith(
                          color: selected
                              ? scheme.onPrimary
                              : disabled
                              ? scheme.onSurfaceVariant.withValues(alpha: 0.5)
                              : scheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// 10 段横向滑杆，每段一行。
///
/// 布局：`[频率标签] [横向滑杆] [dB 值]`，10 行自上而下排列（低频在上、
/// 高频在下，与多数播放器一致）。滑杆直接用 Flutter 原生的横向 [Slider]，
/// 不需要 RotatedBox 旋转。
class _BandsPanel extends StatelessWidget {
  const _BandsPanel({required this.state, required this.ctrl});

  final EqualizerUiState state;
  final EqualizerController ctrl;

  @override
  Widget build(BuildContext context) {
    final enabled = state.supported;

    return Material(
      color: Theme.of(context).cardTheme.color,
      borderRadius: AppRadius.cardBorder,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < kEqualizerBandCount; i++)
              _BandRow(
                index: i,
                gain: state.gains[i],
                enabled: enabled,
                onChanged: (v) => ctrl.setGain(i, v),
                onChangeEnd: (v) => ctrl.setGain(i, v, immediate: true),
              ),
          ],
        ),
      ),
    );
  }
}

/// 单段：频率标签 + 横向滑杆 + 当前 dB。
class _BandRow extends StatelessWidget {
  const _BandRow({
    required this.index,
    required this.gain,
    required this.enabled,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final int index;
  final double gain;
  final bool enabled;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hz = kEqualizerFrequencies[index];
    final label = hz >= 1000
        ? '${(hz / 1000).toStringAsFixed(hz % 1000 == 0 ? 0 : 1)}k'
        : '$hz';

    return Row(
      children: [
        // 频率标签定宽，保证 10 条滑杆左右起点对齐。
        SizedBox(
          width: AppEqualizer.bandLabelWidth,
          child: Text(
            label,
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        Expanded(
          child: Slider(
            value: gain,
            min: -kEqualizerGainLimit,
            max: kEqualizerGainLimit,
            divisions: (kEqualizerGainLimit * 2 * 2).round(), // 0.5 dB 步进
            onChanged: enabled ? onChanged : null,
            onChangeEnd: enabled ? onChangeEnd : null,
          ),
        ),
        // dB 值定宽并右对齐，避免 +15.0 / -0.5 宽度变化时滑杆左右跳。
        SizedBox(
          width: AppEqualizer.gainLabelWidth,
          child: Text(
            _formatGain(gain),
            textAlign: TextAlign.end,
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  /// 0 显示 "0"，正数带 +，保留一位小数。
  static String _formatGain(double v) {
    if (v.abs() < 0.05) return '0';
    final s = v.toStringAsFixed(1);
    return v > 0 ? '+$s' : s;
  }
}

/// 总正增益过高时的削波提示。
///
/// 只是提示，不钳制用户输入——自动压低音量会和手动音量控制打架。
class _ClipWarning extends StatelessWidget {
  const _ClipWarning({required this.state});

  final EqualizerUiState state;

  @override
  Widget build(BuildContext context) {
    final maxPositive = state.gains.fold<double>(0, (m, g) => g > m ? g : m);
    if (maxPositive <= AppEqualizer.clipWarnThreshold) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: scheme.tertiary),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              '最大增益 +${maxPositive.toStringAsFixed(1)} dB，可能产生削波失真。'
              '建议总增益不超过 +${AppEqualizer.clipWarnThreshold.round()} dB。',
              style: TextStyle(
                fontSize: AppText.compact,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
