import 'package:flutter/widgets.dart';
import 'package:responsive_kit/responsive_kit.dart';

import '../responsive/app_responsive.dart';

/// 旧 `WindowClass` 的迁移期桥接（规范 §12）。
///
/// **新代码不要用这里的枚举与 Builder**：交互形态读 `context.tier`
/// （`DeviceTier`），布局粒度读 `context.band`（`WidthBand`）。
/// 这里只为尚未迁移完的调用点保留旧名，阶段 2 结束后删除。
enum WindowClass { compact, medium, expanded }

/// 按宽度归入旧窗口分级（仅迁移期使用）。
///
/// 语义映射：`< sm` → compact，`< md` → medium，其余 expanded。
WindowClass windowClassFromWidth(double width) {
  final band = resolveBand(width, const ResponsiveBreakpoints());
  return switch (band) {
    WidthBand.xs => WindowClass.compact,
    WidthBand.sm => WindowClass.medium,
    WidthBand.md || WidthBand.lg => WindowClass.expanded,
  };
}

extension WindowClassX on BuildContext {
  /// 当前窗口分级。会随窗口尺寸变化重建调用方。
  ///
  /// 迁移期：由 `responsive_kit` 的 `context.band` 推导，保证断点只有一个来源。
  WindowClass get windowClass => switch (band) {
    WidthBand.xs => WindowClass.compact,
    WidthBand.sm => WindowClass.medium,
    WidthBand.md || WidthBand.lg => WindowClass.expanded,
  };
}

/// 窗口跨断点时才重建子树的 [LayoutBuilder]。
///
/// 迁移期保留旧名；新代码用 `BandBuilder`（布局）或 `TierBuilder`（交互）。
class WindowClassBuilder extends StatelessWidget {
  const WindowClassBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, WindowClass windowClass) builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) =>
          builder(context, windowClassFromWidth(constraints.maxWidth)),
    );
  }
}

/// 限制内容行宽并居中。列表/表单默认 960,超过则居中留白;
/// 网格等需要铺满的场景显式传 [double.infinity]。
///
/// 迁移期保留旧名；新代码用 `ContentFrame`。
class CenteredMaxWidth extends StatelessWidget {
  const CenteredMaxWidth({super.key, this.maxWidth = 960, required this.child});

  final double maxWidth;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ContentFrame(maxWidth: maxWidth, child: child);
  }
}
