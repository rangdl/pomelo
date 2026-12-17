import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 键盘焦点可见环（TV 焦点扩展点）。
///
/// [Focus] 节点获得焦点时在 [child] 外围绘制 [Theme.of] 的 `colorScheme.primary`
/// 描边，不依赖业务主题令牌；[borderRadius] 控制圆角，[onTap] 透传给内部
/// [GestureDetector]，配合 [Focus] 的 `onKeyEvent` 支持 Enter/Space 激活。
///
/// 焦点环使用 `Focus.of` 的 `hasFocus` 状态；`canRequestFocus` 默认 true。
/// 后期 TV 常驻焦点样式与方向键遍历在此扩展。
class FocusHighlight extends StatefulWidget {
  const FocusHighlight({
    super.key,
    required this.child,
    this.borderRadius = 12,
    this.onTap,
    this.autofocus = false,
  });

  final Widget child;
  final double borderRadius;
  final VoidCallback? onTap;
  final bool autofocus;

  @override
  State<FocusHighlight> createState() => _FocusHighlightState();
}

class _FocusHighlightState extends State<FocusHighlight> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final radius = BorderRadius.circular(widget.borderRadius);
    return Focus(
      autofocus: widget.autofocus,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      onKeyEvent: (node, event) {
        if (widget.onTap == null) return KeyEventResult.ignored;
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.space)) {
          widget.onTap!.call();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: radius,
            border: _focused ? Border.all(color: primary, width: 2) : null,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
