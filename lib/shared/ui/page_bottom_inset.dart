import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
double pageBottomPadding(
  BuildContext context,
  WidgetRef ref, {
  bool hasNavigation = false,
  bool? hasMiniPlayer,
}) {
  final navHeight = hasNavigation
      ? ref.watch(navBarMetricsProvider).height
      : 0.0;
  // watch 而不是 read：正在播放的曲目从有变无时，页面要重新计算留白。
  final bool miniPlayer = hasMiniPlayer ?? ref.watch(miniPlayerVisibleProvider);
  return bottomInsetFor(
    navHeight: navHeight,
    hasNavigation: hasNavigation,
    hasMiniPlayer: miniPlayer,
  );
}

/// 纯函数版本，便于单测。
///
/// **不含安全区**：浮层自己已经用 `SafeArea` 把内容抬到了 Home Indicator
/// 之上（导航胶囊与独立浮层都是），这里再加一次会多出约 34pt 的空白，
/// 表现为「滚到底还能再往上拉一截」。
double bottomInsetFor({
  required double navHeight,
  required bool hasNavigation,
  required bool hasMiniPlayer,
}) {
  // 没有胶囊时不留胶囊的空间，否则页面底部会凭空多一片空白。
  final playerPart = hasMiniPlayer
      ? AppSpacing.miniPlayerHeight + AppSpacing.floatingStackGap
      : 0.0;
  final navPart = hasNavigation ? navHeight + AppSpacing.floatingStackGap : 0.0;
  return playerPart + navPart + AppSpacing.md;
}
