import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../layout/window_class.dart';
import '../settings/nav_bar_style.dart';
import '../ui/tokens.dart';

/// 迷你播放胶囊是否显示。
///
/// `shared/` 不能 import `features/playback/`（分层硬规则），所以由装配层
/// 在 `app/app.dart` 里覆写这个 provider。默认 `true`：未接播放层时（单测、
/// 启动早期）保守地按「有胶囊」留白，宁可多留一点也不压住内容。
final miniPlayerVisibleProvider = Provider<bool>((ref) => true);

/// 底部浮层（迷你播放胶囊 / 导航胶囊）占用的高度。
///
/// 浮层是**叠在内容之上**的，不占布局高度，所以每个可滚动页面都要自己留出
/// 足够的底部空间，否则最后一行会被压住。
///
/// 之前各页面各写各的：多数用写死的 150，日志页用 `AppSpacing.xl`（16），
/// 结果有的页面底部一大片空白、有的最后一行滚不出来。统一到这里计算。
///
/// 用法（页面级滚动容器）：
/// ```dart
/// final bottom = pageBottomPadding(context, ref, hasNavigation: false);
/// ListView(padding: EdgeInsets.fromLTRB(page, sm, page, bottom));
/// ```
///
/// 一级页面（壳层带底部导航）传 `hasNavigation: true`；二级页面默认 false。
///
/// 宽屏（medium / expanded）的导航是**左侧**侧栏，不占屏幕底部，壳层也不显示
/// 底部导航胶囊，所以传入的 `hasNavigation` 会被忽略——此时底部只剩迷你播放
/// 胶囊。移动端与桌面端看到的是两套布局，留白也必须分开算。
double pageBottomPadding(
  BuildContext context,
  WidgetRef ref, {
  bool hasNavigation = false,
  bool? hasMiniPlayer,
}) {
  final bottomNav = showsBottomNavBar(
    hasNavigation: hasNavigation,
    windowClass: context.windowClass,
  );
  final navHeight = bottomNav ? ref.watch(navBarMetricsProvider).height : 0.0;
  // watch 而不是 read：正在播放的曲目从有变无时，页面要重新计算留白。
  final bool miniPlayer = hasMiniPlayer ?? ref.watch(miniPlayerVisibleProvider);
  // 安全区必须计入：留白是相对**屏幕底部**算的，而浮层（含它内部 SafeArea
  // 抬起的 Home Indicator 区域）一起占掉了屏幕底部这一段。少算这 34pt，
  // 内容滚到底时最后一段就会被导航胶囊盖住。
  //
  // 桌面端窗口不会被 Home Indicator 遮挡，安全区本就是 0，这里的取值天然区分。
  final safeBottom = MediaQuery.paddingOf(context).bottom;
  return bottomInsetFor(
    navHeight: navHeight,
    hasNavigation: bottomNav,
    hasMiniPlayer: miniPlayer,
    safeBottom: safeBottom,
  );
}

/// 当前窗口下是否真的有**底部**导航胶囊。
///
/// 只有 compact（手机竖屏）才把导航放在底部；medium / expanded 的导航是
/// 左侧侧栏，屏幕底部只剩迷你播放胶囊。页面照旧传 `hasNavigation: true`
/// 表示「我是一级页面」，由这里判定实际形态——桌面端和移动端的留白因此
/// 自然不同，页面不用自己判断断点（分层硬规则 1）。
bool showsBottomNavBar({
  required bool hasNavigation,
  required WindowClass windowClass,
}) => hasNavigation && windowClass == WindowClass.compact;

/// 纯函数版本，便于单测。
double bottomInsetFor({
  required double navHeight,
  required bool hasNavigation,
  required bool hasMiniPlayer,
  required double safeBottom,
}) {
  // 没有胶囊时不留胶囊的空间，否则页面底部会凭空多一片空白。
  //
  // 安全区两种情况都要计入：一级页面的导航胶囊、二级页面的独立浮层
  // （`aboveNavigation: false`）内部都用 SafeArea 把内容抬到 Home Indicator
  // 之上，这一段同样占掉屏幕底部的高度。
  final playerPart = hasMiniPlayer
      ? AppSpacing.miniPlayerHeight + AppSpacing.floatingStackGap + safeBottom
      : 0.0;
  final navPart = hasNavigation ? navHeight + AppSpacing.floatingStackGap : 0.0;
  return playerPart + navPart + AppSpacing.md;
}
