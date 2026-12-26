import 'package:flutter/material.dart';

/// 内容高度上限（**上限语义**）：内容短时按内容高度收缩，超过「可用高度 ×
/// [factor]」才封顶，封顶后由内容自身的滚动视口负责滚动。
///
/// 用于长度不定的弹层内容（评论、导入结果列表等）：不再写死像素高度，也不会
/// 像固定比例那样在内容很少时占掉大半屏。
///
/// 父级给的是**紧约束**时（例如桌面右侧面板里 `Expanded` 包住的内容），
/// `ConstrainedBox` 的上限会被父级下限顶掉，等于不生效——与 `showAppPanel`
/// 桌面端铺满高度的设计一致。
class HeightCap extends StatelessWidget {
  const HeightCap({super.key, required this.factor, required this.child});

  /// 高度上限占可用高度的比例（如 [AppLayout.mobileListSheetHeightFactor]）。
  final double factor;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // 高度无界时没有「可用高度」可算，直接放行。
        if (!constraints.hasBoundedHeight) return child;
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: constraints.maxHeight * factor,
          ),
          child: child,
        );
      },
    );
  }
}
