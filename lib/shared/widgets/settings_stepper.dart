import 'dart:async';

import 'package:flutter/material.dart';

import '../ui/tokens.dart';
import 'settings_item.dart';

/// 数值类设置项：右侧 `[−] 数值 [+]`，点一下就调一档，不再弹层。
///
/// 适用于音量、播放速度、歌词偏移这类连续数值设置。相比「点开弹层再拖滑杆」，
/// 行内步进器少一次交互且能实时看到当前值；长按左右按钮可连续调整
/// （400ms 后每 80ms 一档），否则 100%→0% 要点 20 次。
///
/// 到边界时对应按钮自动禁用；数值用等宽数字并给最小宽度，位数变化时不跳动。
class StepperSettingItem extends StatefulWidget {
  const StepperSettingItem({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.step,
    required this.labelOf,
    required this.onChanged,
    this.subtitle,
    this.enabled = true,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final double value;
  final double min;
  final double max;
  final double step;

  /// 当前值的显示文案（如 `100%`、`1.05x`、`+0.5 秒`）。
  final String Function(double value) labelOf;
  final ValueChanged<double> onChanged;
  final bool enabled;

  /// 长按后开始连续调整的延迟。
  static const Duration longPressDelay = Duration(milliseconds: 400);

  /// 连续调整的步进间隔。
  static const Duration repeatInterval = Duration(milliseconds: 80);

  @override
  State<StepperSettingItem> createState() => _StepperSettingItemState();
}

class _StepperSettingItemState extends State<StepperSettingItem> {
  /// 本次按压期间的本地值：外部状态（如 mpv 音量流）回读有延迟时，
  /// 连续点击不会因为 `widget.value` 还是旧值而卡在同一档。
  double? _local;

  Timer? _pressTimer;
  Timer? _repeatTimer;

  /// 本次按压是否已经触发过长按（松手时吞掉 IconButton 的 onPressed）。
  bool _longTriggered = false;
  bool _pressing = false;

  @override
  void didUpdateWidget(StepperSettingItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部值变了且当前没在按压 → 交还外部值（保持与播放器/其它入口同步）。
    if (_local != null && !_pressing && widget.value != oldWidget.value) {
      setState(() => _local = null);
    }
  }

  @override
  void dispose() {
    _pressTimer?.cancel();
    _repeatTimer?.cancel();
    super.dispose();
  }

  double get _current => _local ?? widget.value;

  bool get _atMin => _current <= widget.min + widget.step / 2;
  bool get _atMax => _current >= widget.max - widget.step / 2;

  bool _canMove(double delta) => delta > 0 ? !_atMax : !_atMin;

  double _snap(double value) {
    final clamped = value.clamp(widget.min, widget.max);
    final steps = ((clamped - widget.min) / widget.step).round();
    final snapped = widget.min + steps * widget.step;
    return double.parse(
      snapped.clamp(widget.min, widget.max).toStringAsFixed(6),
    );
  }

  void _apply(double delta) {
    if (!widget.enabled) return;
    final base = _current;
    final next = _snap(base + delta);
    if ((next - base).abs() < 1e-9) return;
    setState(() => _local = next);
    widget.onChanged(next);
  }

  void _startPress(double delta) {
    if (!widget.enabled || !_canMove(delta)) return;
    _pressing = true;
    _longTriggered = false;
    _pressTimer?.cancel();
    _repeatTimer?.cancel();
    _pressTimer = Timer(StepperSettingItem.longPressDelay, () {
      if (!_canMove(delta)) return;
      _longTriggered = true;
      _apply(delta);
      // 到边界就停掉定时器，不要空转。
      if (!_canMove(delta)) return;
      _repeatTimer = Timer.periodic(StepperSettingItem.repeatInterval, (_) {
        if (!_canMove(delta)) {
          _repeatTimer?.cancel();
          _repeatTimer = null;
          return;
        }
        _apply(delta);
      });
    });
  }

  void _endPress() {
    _pressing = false;
    _pressTimer?.cancel();
    _repeatTimer?.cancel();
    _pressTimer = null;
    _repeatTimer = null;
    if (_longTriggered) {
      // 松手后 IconButton 可能还会补一个 onPressed（tap 识别器先于
      // 本轮事件派发结束触发），这里延到微任务再复位：既吞掉这次补的
      // 点击，也保证下一次按压不会被吞。
      scheduleMicrotask(() => _longTriggered = false);
    }
  }

  void _handleTap(double delta) {
    if (_longTriggered) {
      // 长按已经连续调过，松手时不要再补一档。
      _longTriggered = false;
      return;
    }
    _apply(delta);
  }

  Widget _stepButton({
    required IconData icon,
    required String tooltip,
    required double delta,
    required bool disabled,
  }) {
    final blocked = disabled || !widget.enabled;
    return Listener(
      onPointerDown: blocked ? null : (_) => _startPress(delta),
      onPointerUp: (_) => _endPress(),
      onPointerCancel: (_) => _endPress(),
      child: IconButton(
        tooltip: tooltip,
        icon: Icon(icon, size: 20),
        onPressed: blocked ? null : () => _handleTap(delta),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints.tightFor(
          width: AppLayout.stepperButtonSize,
          height: AppLayout.stepperButtonSize,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.enabled;
    final valueText = widget.labelOf(_current);
    final trailing = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _stepButton(
          icon: Icons.remove_rounded,
          tooltip: '${widget.title}减小',
          delta: -widget.step,
          disabled: _atMin,
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: AppLayout.stepperValueMinWidth,
          ),
          child: Semantics(
            liveRegion: true,
            excludeSemantics: true,
            label: '${widget.title}：$valueText',
            child: Text(
              valueText,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                fontWeight: FontWeight.w600,
                color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        _stepButton(
          icon: Icons.add_rounded,
          tooltip: '${widget.title}增大',
          delta: widget.step,
          disabled: _atMax,
        ),
      ],
    );
    return SettingsItem(
      icon: widget.icon,
      title: widget.title,
      subtitle: widget.subtitle,
      showChevron: false,
      trailing: trailing,
    );
  }
}
