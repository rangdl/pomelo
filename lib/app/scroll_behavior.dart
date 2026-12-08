import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// 全局滚动手感：桌面端对齐移动端。
///
/// Flutter 桌面端默认有两条限制，让「滚到底再继续拉」这个动作根本做不出来：
///
/// 1. `ScrollBehavior.dragDevices` 不含鼠标——只有滚轮和触控板能滚，
///    按住左键拖动页面没有任何反应；
/// 2. Windows / Linux 的默认物理是 `ClampingScrollPhysics`——滚到底就是
///    到底，拉不出 overscroll，也就不会有回弹。
///
/// 结果是与滚动位置相关的问题（例如「到底之后再拉会跳」）只能在真机上
/// 复现。这里把两端对齐：
///
/// - 鼠标左键按住拖动也能滚动，与触屏拖拽一致；
/// - 桌面平台改用 `BouncingScrollPhysics`，到底后可以继续拉、松手回弹，
///   与 iOS 行为相同（macOS 基类本来就回弹，保持它自己的快速减速）。
class PomeloScrollBehavior extends MaterialScrollBehavior {
  const PomeloScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
    ...super.dragDevices,
    PointerDeviceKind.mouse,
  };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    switch (getPlatform(context)) {
      case TargetPlatform.windows:
      case TargetPlatform.linux:
        // 基类这里给的是 ClampingScrollPhysics；换成与 iOS 相同的回弹。
        // 父级跟 Flutter 内置的 _bouncingPhysics 保持一致：RangeMaintaining
        // 会在内容变短时把越界的滚动位置收回，避免留白被算错。
        return const BouncingScrollPhysics(
          parent: RangeMaintainingScrollPhysics(),
        );
      case TargetPlatform.macOS:
      case TargetPlatform.iOS:
      case TargetPlatform.android:
      case TargetPlatform.fuchsia:
        return super.getScrollPhysics(context);
    }
  }
}
