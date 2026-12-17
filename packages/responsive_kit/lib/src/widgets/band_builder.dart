import '../band.dart';
import '../context.dart';

import 'package:flutter/widgets.dart';

/// 按 [WidthBand] 重建子树的 builder。
///
/// 为了在桌面窄窗里也拿到**局部约束**对应的档位，band 通过 `LayoutBuilder`
/// 按父级约束宽度计算，而不是只看整窗宽度。
class BandBuilder extends StatelessWidget {
  const BandBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, WidthBand band) builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        return builder(context, context.bandForWidth(width));
      },
    );
  }
}
