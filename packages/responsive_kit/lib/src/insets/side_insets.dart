import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// 左右系统安全区中较大的一侧：内容在两侧都要避开这么多。
double sideInsetFor(EdgeInsets padding) =>
    math.max(padding.left, padding.right);

/// 当前上下文左右系统安全区中较大的一侧（取 `MediaQuery.padding`）。
double sideInsetOf(BuildContext context) =>
    sideInsetFor(MediaQuery.paddingOf(context));

/// 把左右系统 inset 镜像为 `max(left, right)`。
///
/// 手机横屏时挖孔或导航条通常只报在一侧；镜像后左右对称，居中内容不会
/// 偏移，左右按键也保持对称。只改 padding / viewPadding /
/// systemGestureInsets 的左右值，不改 viewInsets 与窗口尺寸。
class MirroredSideInsets extends StatelessWidget {
  const MirroredSideInsets({super.key, required this.child});

  final Widget child;

  /// 把 [e] 的左右 inset 镜像为较大的一侧；[cutout] 可额外指定最小侧边距。
  static EdgeInsets mirror(EdgeInsets e, [double cutout = 0]) {
    final side = math.max(sideInsetFor(e), cutout);
    return EdgeInsets.fromLTRB(side, e.top, side, e.bottom);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(
        padding: mirror(media.padding),
        viewPadding: mirror(media.viewPadding),
        systemGestureInsets: mirror(media.systemGestureInsets),
      ),
      child: child,
    );
  }
}

/// 按镜像后的左右 inset 给 [child] 留边，并清除后代看到的横向系统 inset，
/// 让后代像没有挖孔一样布局。
///
/// 不绘制背景：页面背景仍可铺满到屏幕边缘。上下系统安全区保留在
/// `MediaQuery.padding` 中，由后代 `SafeArea` 或页面自行处理。
///
/// 后代看到的 `MediaQuery.size.width` 为扣除左右留边后的可用内容宽度，因此
/// 后代 `context.band` 按可用宽度判定；需要整窗档位请在 `SideSafeArea` 外读取。
class SideSafeArea extends StatelessWidget {
  const SideSafeArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final inset = sideInsetFor(media.padding);
    EdgeInsets trim(EdgeInsets e) => EdgeInsets.fromLTRB(0, e.top, 0, e.bottom);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: inset),
      child: MediaQuery(
        data: media.copyWith(
          size: Size(
            math.max(0, media.size.width - 2 * inset),
            media.size.height,
          ),
          padding: trim(media.padding),
          viewPadding: trim(media.viewPadding),
          viewInsets: trim(media.viewInsets),
          systemGestureInsets: trim(media.systemGestureInsets),
        ),
        child: child,
      ),
    );
  }
}
