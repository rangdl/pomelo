import '../band.dart';
import '../context.dart';
import '../tier.dart';

import 'package:flutter/widgets.dart';

/// 同时提供 [DeviceTier] 与 [WidthBand] 的 builder。
///
/// - `tier` 取 `context.tier`（交互分级，受 `ResponsiveScope.tierOverride` 影响）；
/// - `band` 取 `LayoutBuilder` 约束宽度算出的档位（桌面窄窗也正确）。
class ResponsiveBuilder extends StatelessWidget {
  const ResponsiveBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, DeviceTier tier, WidthBand band)
  builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        return builder(context, context.tier, context.bandForWidth(width));
      },
    );
  }
}
