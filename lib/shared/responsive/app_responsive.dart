/// 应用层响应式适配：把 `responsive_kit` 的框架概念与 Pomelo 的视觉令牌
/// 绑在一起，业务页面只 import 这一层（规范 §2.2）。
library;

import 'package:flutter/material.dart';
import 'package:responsive_kit/responsive_kit.dart';

export 'package:responsive_kit/responsive_kit.dart';

/// 框架配置：断点沿用行业标准，媒体网格列数对齐 Pomelo 既有取值
/// （xs 3 / sm 4 / md 5 / lg 6，见 docs/responsive-ui-spec.md §4）。
const ResponsiveConfig appResponsiveConfig = ResponsiveConfig(
  gridColumns: {
    WidthBand.xs: 3,
    WidthBand.sm: 4,
    WidthBand.md: 5,
    WidthBand.lg: 6,
  },
);

/// 旧 `WindowClass` → 新两套体系的迁移期桥接。
///
/// - 交互形态判断：`WindowClass.compact` 视作 `DeviceTier.mobile`，
///   其余视作非 mobile；
/// - 布局粒度判断：宽屏分栏沿用旧 `expanded` 语义（`WidthBand.md/lg`）。
///
/// 新代码不要用这里的桥接，直接读 `context.tier` / `context.band`。
extension LegacyWindowClassBridge on BuildContext {
  /// 旧 `WindowClass` 语义的「是否 compact」（mobile 交互模型）。
  bool get isCompactTier => tier == DeviceTier.mobile;

  /// 旧 `WindowClass` 语义的「是否 expanded」（宽屏分栏布局）。
  bool get isExpandedLayout => band == WidthBand.md || band == WidthBand.lg;
}

/// 项目内通用的响应式作用域：注入 [appResponsiveConfig]。
///
/// 放在 `MaterialApp.builder` 里，测试与预览可用 `tierOverride` /
/// `bandOverride` 强制指定分级。
class AppResponsiveScope extends StatelessWidget {
  const AppResponsiveScope({
    super.key,
    this.tierOverride,
    this.bandOverride,
    this.tvDetector,
    required this.child,
  });

  final DeviceTier? tierOverride;
  final WidthBand? bandOverride;
  final TvDetector? tvDetector;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ResponsiveScope(
      config: appResponsiveConfig,
      tierOverride: tierOverride,
      bandOverride: bandOverride,
      tvDetector: tvDetector,
      child: child,
    );
  }
}
