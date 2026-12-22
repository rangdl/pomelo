import 'band.dart';

import 'package:flutter/foundation.dart';

/// 框架配置：断点阈值 + 各档布局取值。由宿主通过 `ResponsiveScope` 注入。
@immutable
class ResponsiveConfig {
  const ResponsiveConfig({
    this.breakpoints = const ResponsiveBreakpoints(),
    this.gridColumns = const {
      WidthBand.xs: 3,
      WidthBand.sm: 4,
      WidthBand.md: 5,
      WidthBand.lg: 6,
    },
  });

  final ResponsiveBreakpoints breakpoints;

  /// 各宽度档下的媒体网格列数。
  final Map<WidthBand, int> gridColumns;

  /// 内容最大宽度：xs 满宽（`double.infinity`），sm 720，md/lg 960。
  double contentMaxWidth(WidthBand band) {
    switch (band) {
      case WidthBand.xs:
        return double.infinity;
      case WidthBand.sm:
        return 720;
      case WidthBand.md:
      case WidthBand.lg:
        return 960;
    }
  }
}
