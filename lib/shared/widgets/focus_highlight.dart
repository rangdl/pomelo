import 'package:flutter/material.dart';

import '../ui/tokens.dart';

/// 键盘焦点可见环（规范 §5.1 / §8 的 FocusHighlight）。
///
/// 包裹可聚焦组件（`ListTile` / `InkWell` / `Button` 等），当其中任意后代
/// 通过键盘获得焦点时，在外围绘制一圈 `colorScheme.primary` 描边。
///
/// - 触摸点击不会让 `InkWell` 抢焦点，因此触摸操作时不会误显示焦点环；
/// - 本组件自身的 [Focus] 不参与 Tab 遍历（`canRequestFocus: false`），
///   焦点顺序仍由内部的可聚焦控件决定；
/// - TV 常驻焦点样式留待后续阶段在此扩展。
class AppFocusHighlight extends StatefulWidget {
  const AppFocusHighlight({
    super.key,
    required this.child,
    this.borderRadius = AppRadius.card,
  });

  final Widget child;

  /// 焦点环圆角，与内部控件的圆角保持一致。
  final double borderRadius;

  @override
  State<AppFocusHighlight> createState() => _AppFocusHighlightState();
}

class _AppFocusHighlightState extends State<AppFocusHighlight> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onFocusChange: (focused) {
        if (_focused != focused) setState(() => _focused = focused);
      },
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.borderRadius),
          border: _focused ? Border.all(color: primary, width: 2) : null,
        ),
        child: widget.child,
      ),
    );
  }
}
