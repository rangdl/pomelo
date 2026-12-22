import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../responsive/app_responsive.dart';
import '../ui/tokens.dart';

/// 迷你播放胶囊是否显示。
///
/// `shared/` 不能 import `features/playback/`（分层硬规则），所以由装配层
/// 在 `app/app.dart` 里覆写这个 provider。默认 `true`：未接播放层时（单测、
/// 启动早期）保守地按「有胶囊」留白，宁可多留一点也不压住内容。
final miniPlayerVisibleProvider = Provider<bool>((ref) => true);

/// 底部浮层的**实测**高度与留白参数。
///
/// 浮层是叠在内容之上的，不占布局高度，所以每个可滚动页面都要自己留出
/// 足够的底部空间。各字段由壳层 / 迷你播放条在渲染后上报（见
/// [FloatingHeightReporter]），不再用 `AppSpacing.miniPlayerHeight` 估算。
///
/// 这个数据类保存应用层**实测上报**的高度；底部留白的计算公式收敛在
/// `responsive_kit` 的 `computeBottomInset`（经 [bottomInsetFromMeasured]
/// 调用），[pageBottomPadding] 是宿主薄封装（规范 §10 / §12）。
class FloatingInsets {
  const FloatingInsets({
    this.miniPlayerHeight = 0,
    this.navHeight = 0,
    this.stackGap = AppSpacing.floatingStackGap,
    this.safeBottom = 0,
    this.trailingBuffer = AppSpacing.md,
  });

  /// 迷你播放胶囊实测高度（不含外层间距 / 安全区）。
  final double miniPlayerHeight;

  /// 底部导航胶囊实测高度（含玻璃外框，不含安全区）。
  final double navHeight;

  /// 迷你播放胶囊与导航胶囊之间的间距。
  final double stackGap;

  /// 上报时的底部安全区。`pageBottomPadding` 仍以实时
  /// `MediaQuery.paddingOf(context).bottom` 为准，这里保留字段供上报快照
  /// 与测试断言使用。
  final double safeBottom;

  /// 末行缓冲：保证最后一行与浮层之间还有一点呼吸空间。
  final double trailingBuffer;

  FloatingInsets copyWith({
    double? miniPlayerHeight,
    double? navHeight,
    double? stackGap,
    double? safeBottom,
    double? trailingBuffer,
  }) {
    return FloatingInsets(
      miniPlayerHeight: miniPlayerHeight ?? this.miniPlayerHeight,
      navHeight: navHeight ?? this.navHeight,
      stackGap: stackGap ?? this.stackGap,
      safeBottom: safeBottom ?? this.safeBottom,
      trailingBuffer: trailingBuffer ?? this.trailingBuffer,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FloatingInsets &&
          other.miniPlayerHeight == miniPlayerHeight &&
          other.navHeight == navHeight &&
          other.stackGap == stackGap &&
          other.safeBottom == safeBottom &&
          other.trailingBuffer == trailingBuffer;

  @override
  int get hashCode => Object.hash(
    miniPlayerHeight,
    navHeight,
    stackGap,
    safeBottom,
    trailingBuffer,
  );
}

/// 底部浮层实测高度的全局状态。
class FloatingInsetsNotifier extends Notifier<FloatingInsets> {
  @override
  FloatingInsets build() => const FloatingInsets();

  /// 上报迷你播放胶囊的实测高度；无播放时传 0。
  void setMiniPlayerHeight(double height) {
    final next = height <= 0 ? 0.0 : height;
    if (next == state.miniPlayerHeight) return;
    state = state.copyWith(miniPlayerHeight: next);
  }

  /// 上报底部导航胶囊的实测高度；宽屏侧栏导航 / 未显示时传 0。
  void setNavHeight(double height) {
    final next = height <= 0 ? 0.0 : height;
    if (next == state.navHeight) return;
    state = state.copyWith(navHeight: next);
  }

  /// 整体替换（测试与后续框架层接入用）。
  void set(FloatingInsets insets) {
    if (insets == state) return;
    state = insets;
  }
}

final floatingInsetsProvider =
    NotifierProvider<FloatingInsetsNotifier, FloatingInsets>(
      FloatingInsetsNotifier.new,
    );

/// 用 `GlobalKey` 在 post-frame 读取子组件实际渲染高度并上报。
///
/// 只在高度变化时回调，且测量放在帧后，不会在 build 期写状态造成循环。
/// 配合 [SizeChangedLayoutNotifier] 覆盖布局变化（如导航胶囊高度调整）。
class FloatingHeightReporter extends StatefulWidget {
  const FloatingHeightReporter({
    super.key,
    required this.child,
    required this.onHeightChanged,
  });

  final Widget child;
  final ValueChanged<double> onHeightChanged;

  @override
  State<FloatingHeightReporter> createState() => _FloatingHeightReporterState();
}

class _FloatingHeightReporterState extends State<FloatingHeightReporter> {
  final GlobalKey _measureKey = GlobalKey();
  double? _lastHeight;
  bool _scheduled = false;

  void _scheduleMeasure() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted) return;
      final renderObject = _measureKey.currentContext?.findRenderObject();
      if (renderObject is! RenderBox || !renderObject.hasSize) return;
      final height = renderObject.size.height;
      final last = _lastHeight;
      if (last != null && (height - last).abs() < 0.5) return;
      _lastHeight = height;
      widget.onHeightChanged(height);
    });
  }

  @override
  Widget build(BuildContext context) {
    _scheduleMeasure();
    return SizeChangedLayoutNotifier(
      child: NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (_) {
          _scheduleMeasure();
          return false;
        },
        child: KeyedSubtree(key: _measureKey, child: widget.child),
      ),
    );
  }
}

/// 底部浮层（迷你播放胶囊 / 导航胶囊）占用的高度。
///
/// 浮层是**叠在内容之上**的，不占布局高度，所以每个可滚动页面都要自己留出
/// 足够的底部空间，否则最后一行会被压住。
///
/// 高度来自壳层与迷你播放条的**实测上报**（[floatingInsetsProvider]），
/// 不再用常量估算。页面级滚动容器统一用本函数计算底部留白。
///
/// 用法（页面级滚动容器）：
/// ```dart
/// final bottom = pageBottomPadding(context, ref, hasNavigation: false);
/// ListView(padding: EdgeInsets.fromLTRB(page, sm, page, bottom));
/// ```
///
/// 一级页面（壳层带底部导航）传 `hasNavigation: true`；二级页面默认 false。
///
/// 宽屏（tablet / desktop）的导航是**左侧**侧栏，不占屏幕底部，壳层也不显示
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
    tier: context.tier,
  );
  final insets = ref.watch(floatingInsetsProvider);
  // watch 而不是 read：正在播放的曲目从有变无时，页面要重新计算留白。
  final bool miniPlayer = hasMiniPlayer ?? ref.watch(miniPlayerVisibleProvider);
  // 安全区必须计入：留白是相对**屏幕底部**算的，而浮层（含它内部 SafeArea
  // 抬起的 Home Indicator 区域）一起占掉了屏幕底部这一段。
  //
  // 桌面端窗口不会被 Home Indicator 遮挡，安全区本就是 0，这里的取值天然区分。
  final safeBottom = MediaQuery.paddingOf(context).bottom;
  return bottomInsetFromMeasured(
    miniPlayerHeight: miniPlayer ? insets.miniPlayerHeight : 0,
    navHeight: bottomNav ? insets.navHeight : 0,
    stackGap: insets.stackGap,
    safeBottom: safeBottom,
    trailingBuffer: insets.trailingBuffer,
  );
}

/// 当前设备下是否真的有**底部**导航胶囊。
///
/// 只有 `DeviceTier.mobile` 才把导航放在底部；tablet / desktop 的导航是
/// 左侧侧栏，屏幕底部只剩迷你播放胶囊。页面照旧传 `hasNavigation: true`
/// 表示「我是一级页面」，由这里判定实际形态——桌面端和移动端的留白因此
/// 自然不同，页面不用自己判断断点（分层硬规则 1）。
bool showsBottomNavBar({
  required bool hasNavigation,
  required DeviceTier tier,
}) => hasNavigation && tier == DeviceTier.mobile;

/// 按实测高度累加底部留白。
///
/// 规则：
/// - 迷你播放胶囊高度 > 0 时计入其高度；
/// - 底部导航高度 > 0 时计入其高度；
/// - 只要存在任意浮层，间距 [stackGap] 只加**一次**（不再每项各加一次）；
/// - 最后加安全区与末行缓冲 [trailingBuffer]。
double bottomInsetFromMeasured({
  required double miniPlayerHeight,
  required double navHeight,
  required double stackGap,
  required double safeBottom,
  double trailingBuffer = AppSpacing.md,
}) {
  // 公式实现收敛在框架包，应用层只做薄封装（规范 §10 / §12）。
  return computeBottomInset(
    miniPlayerHeight: miniPlayerHeight,
    navHeight: navHeight,
    stackGap: stackGap,
    safeBottom: safeBottom,
    trailingBuffer: trailingBuffer,
  );
}

/// 旧 API：保留签名并委托 [bottomInsetFromMeasured]。
///
/// [miniPlayerHeight] 为实测高度；未提供时按 0 处理（不再使用常量估算）。
double bottomInsetFor({
  required double navHeight,
  required bool hasNavigation,
  required bool hasMiniPlayer,
  required double safeBottom,
  double miniPlayerHeight = 0,
  double stackGap = AppSpacing.floatingStackGap,
  double trailingBuffer = AppSpacing.md,
}) {
  return bottomInsetFromMeasured(
    miniPlayerHeight: hasMiniPlayer ? miniPlayerHeight : 0,
    navHeight: hasNavigation ? navHeight : 0,
    stackGap: stackGap,
    safeBottom: safeBottom,
    trailingBuffer: trailingBuffer,
  );
}
