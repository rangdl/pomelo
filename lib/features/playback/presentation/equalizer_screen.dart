import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/section_header.dart';
import '../application/equalizer_controller.dart';
import '../domain/equalizer.dart';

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
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            AppSpacing.floatingPlayerInset,
          ),
          children: [
            if (state.probed && !state.supported) _UnsupportedBanner(state),
            if (state.applyFailed) const _ApplyFailedBanner(),
            _EnableSwitch(state: state, ctrl: ctrl),
            const SizedBox(height: AppSpacing.lg),
            const SectionHeader('预设'),
            _PresetRow(state: state, ctrl: ctrl),
            const SizedBox(height: AppSpacing.lg),
            const SectionHeader('频段'),
            _BandsPanel(state: state, ctrl: ctrl),
            const SizedBox(height: AppSpacing.md),
            _ClipWarning(state: state),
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

class _PresetRow extends StatelessWidget {
  const _PresetRow({required this.state, required this.ctrl});

  final EqualizerUiState state;
  final EqualizerController ctrl;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final disabled = !state.supported;
    return SizedBox(
      height: AppEqualizer.presetRowHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: EqualizerPreset.values.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.sm),
        itemBuilder: (context, i) {
          final preset = EqualizerPreset.values[i];
          final selected = state.preset == preset;
          return ChoiceChip(
            label: Text(preset.label),
            selected: selected,
            onSelected: disabled ? null : (_) => ctrl.applyPreset(preset),
            labelStyle: TextStyle(
              fontSize: AppText.cardTitle,
              color: selected ? scheme.onPrimary : null,
            ),
            selectedColor: scheme.primary,
          );
        },
      ),
    );
  }
}

/// 10 段竖向滑杆。
///
/// 手机宽度放不下 10 条，横向滚动；桌面端直接均分。竖向滑杆用
/// [RotatedBox] 把横向 Slider 转 90°，这是 Flutter 里唯一不引入额外依赖
/// 的做法。
class _BandsPanel extends StatelessWidget {
  const _BandsPanel({required this.state, required this.ctrl});

  final EqualizerUiState state;
  final EqualizerController ctrl;

  @override
  Widget build(BuildContext context) {
    final enabled = state.supported;
    // 断点只从 windowClass 来（AGENTS.md 硬规则 1）：medium 及以上放得下，
    // compact（手机竖屏）用横向滚动。
    final wide = context.windowClass != WindowClass.compact;

    final bands = <Widget>[
      for (var i = 0; i < kEqualizerBandCount; i++)
        _BandSlider(
          index: i,
          gain: state.gains[i],
          enabled: enabled,
          width: AppEqualizer.bandWidth,
          onChanged: (v) => ctrl.setGain(i, v),
          onChangeEnd: (v) => ctrl.setGain(i, v, immediate: true),
        ),
    ];

    final child = wide
        ? Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: bands)
        : SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: Row(children: bands),
          );

    return Material(
      color: Theme.of(context).cardTheme.color,
      borderRadius: AppRadius.cardBorder,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xs,
          vertical: AppSpacing.md,
        ),
        child: child,
      ),
    );
  }
}

class _BandSlider extends StatelessWidget {
  const _BandSlider({
    required this.index,
    required this.gain,
    required this.enabled,
    required this.width,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final int index;
  final double gain;
  final bool enabled;
  final double width;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hz = kEqualizerFrequencies[index];
    final label = hz >= 1000
        ? '${(hz / 1000).toStringAsFixed(hz % 1000 == 0 ? 0 : 1)}k'
        : '$hz';

    return SizedBox(
      width: width,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _formatGain(gain),
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          SizedBox(
            height: AppEqualizer.bandSliderLength,
            // 旋转 -90°：横向 Slider 变竖向，向右拖 = 增大。
            child: RotatedBox(
              quarterTurns: 3,
              child: Slider(
                value: gain,
                min: -kEqualizerGainLimit,
                max: kEqualizerGainLimit,
                divisions: (kEqualizerGainLimit * 2 * 2).round(), // 0.5 dB 步进
                onChanged: enabled ? onChanged : null,
                onChangeEnd: enabled ? onChangeEnd : null,
              ),
            ),
          ),
          Text(
            label,
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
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
