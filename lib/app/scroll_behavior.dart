import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../shared/responsive/app_responsive.dart';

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

  /// 桌面端（`DeviceTier.desktop`）给所有竖向滚动容器挂可拖动滚动条；
  /// 移动端/平板不显示滚动条（规范 §5.1：滚动条只在桌面端出现）。
  ///
  /// 不能沿用基类按平台判断（只看 TargetPlatform），否则平板外接键盘、
  /// 桌面端非 Windows 平台等场景会不一致；这里以响应式分级为唯一依据。
  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (axisDirectionToAxis(details.direction) != Axis.vertical) {
      return child;
    }
    if (context.tier != DeviceTier.desktop) return child;
    final controller = details.controller;
    if (controller == null) return child;
    return Scrollbar(controller: controller, child: child);
  }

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
