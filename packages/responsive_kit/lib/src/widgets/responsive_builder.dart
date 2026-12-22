import '../band.dart';
import '../context.dart';
import '../tier.dart';

import 'package:flutter/widgets.dart';

/// 同时提供 [DeviceTier] 与 [WidthBand] 的 builder。
///
/// - `tier` 取 `context.tier`（交互分级，受 `ResponsiveScope.tierOverride` 影响）；
/// - `band` 宽度按局部约束（`LayoutBuilder` 的约束宽度）、高度取窗口高度
///   （`MediaQuery.sizeOf`），经 `context.bandForSize` 落档（桌面窄窗也正确，
///   并保留高度降级）。
class ResponsiveBuilder extends StatelessWidget {
  const ResponsiveBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, DeviceTier tier, WidthBand band)
  builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = MediaQuery.sizeOf(context);
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : size.width;
        final height = size.height;
        return builder(
          context,
          context.tier,
          context.bandForSize(Size(width, height)),
        );
      },
    );
  }
}
