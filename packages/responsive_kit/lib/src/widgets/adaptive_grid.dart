import '../band.dart';
import '../config.dart';
import '../context.dart';
import '../scope.dart';

import 'package:flutter/widgets.dart';

/// 媒体网格的统一入口：列数由当前 [WidthBand] 对应的
/// `ResponsiveConfig.gridColumns` 决定，页面禁止写死 `crossAxisCount`。
abstract final class AdaptiveGrid {
  /// 当前宽度档的列数（默认 xs 3 / sm 4 / md 5 / lg 6，可经配置覆盖）。
  static int columns(BuildContext context) {
    final config =
        ResponsiveScope.maybeOf(context)?.config ?? const ResponsiveConfig();
    return config.gridColumns[context.band]!;
  }

  /// 可直接交给 `GridView` / `SliverGrid` 的 delegate。
  ///
  /// [spacing] 同时作为主轴与交叉轴间距，默认 12；[childAspectRatio] 默认 1。
  static SliverGridDelegateWithFixedCrossAxisCount delegate(
    BuildContext context, {
    double childAspectRatio = 1,
    double spacing = 12,
  }) {
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns(context),
      childAspectRatio: childAspectRatio,
      mainAxisSpacing: spacing,
      crossAxisSpacing: spacing,
    );
  }
}
