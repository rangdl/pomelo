import '../band.dart';
import '../context.dart';

import 'package:flutter/widgets.dart';

/// 按 [WidthBand] 重建子树的 builder。
///
/// 宽度按局部约束（`LayoutBuilder` 的约束宽度）计算，高度取窗口高度
/// （`MediaQuery.sizeOf`），经 `context.bandForSize` 落档，因此在桌面窄窗里
/// 也能拿到局部约束对应的档位，同时保留高度降级（如横屏手机降为 `xs`）。
class BandBuilder extends StatelessWidget {
  const BandBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, WidthBand band) builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = MediaQuery.sizeOf(context);
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : size.width;
        final height = size.height;
        return builder(context, context.bandForSize(Size(width, height)));
      },
    );
  }
}
