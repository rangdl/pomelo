// ignore_for_file: prefer_initializing_formals
import 'package:flutter/widgets.dart';

/// 底部留白的末行缓冲（逻辑像素）。
const double kDefaultTrailingBuffer = 12;

/// 纯函数：按宿主声明的浮层实测高度累加底部留白。
///
/// 规则（gap 只加一次）：
/// - `miniPlayerHeight > 0` → 计入 `miniPlayerHeight`；
/// - `navHeight > 0` → 计入 `navHeight`；
/// - 只要存在任意浮层，`stackGap` 只加**一次**（不再每项各加一次）；
/// - 最后统一加 `safeBottom + trailingBuffer`。
///
/// 浮层隐藏（高度 0）时不计入，也不占 gap。
double computeBottomInset({
  required double miniPlayerHeight,
  required double navHeight,
  required double stackGap,
  required double safeBottom,
  double trailingBuffer = kDefaultTrailingBuffer,
}) {
  final hasMini = miniPlayerHeight > 0;
  final hasNav = navHeight > 0;
  final floatingHeight =
      (hasMini ? miniPlayerHeight : 0.0) + (hasNav ? navHeight : 0.0);
  final gap = (hasMini || hasNav) ? stackGap : 0.0;
  return floatingHeight + gap + safeBottom + trailingBuffer;
}

/// 浮层实测高度控制器：壳层把迷你播放胶囊、底部导航胶囊的实际渲染高度写进来。
///
/// 写入后 `notifyListeners()`，依赖它的页面会随浮层显隐/高度变化重新计算留白。
class FloatingInsetsController extends ChangeNotifier {
  FloatingInsetsController({
    double miniPlayerHeight = 0,
    double navHeight = 0,
    double stackGap = 8,
    double safeBottom = 0,
    this.trailingBuffer = kDefaultTrailingBuffer,
  }) : _miniPlayerHeight = miniPlayerHeight,
       _navHeight = navHeight,
       _stackGap = stackGap,
       _safeBottom = safeBottom;

  double _miniPlayerHeight;
  double _navHeight;
  double _stackGap;
  double _safeBottom;

  /// 末行缓冲，默认 12。
  final double trailingBuffer;

  double get miniPlayerHeight => _miniPlayerHeight;
  double get navHeight => _navHeight;
  double get stackGap => _stackGap;
  double get safeBottom => _safeBottom;

  set miniPlayerHeight(double value) {
    if (_miniPlayerHeight == value) return;
    _miniPlayerHeight = value;
    notifyListeners();
  }

  set navHeight(double value) {
    if (_navHeight == value) return;
    _navHeight = value;
    notifyListeners();
  }

  set stackGap(double value) {
    if (_stackGap == value) return;
    _stackGap = value;
    notifyListeners();
  }

  set safeBottom(double value) {
    if (_safeBottom == value) return;
    _safeBottom = value;
    notifyListeners();
  }

  /// 当前控制器对应的底部留白。
  double get bottomInset => computeBottomInset(
    miniPlayerHeight: _miniPlayerHeight,
    navHeight: _navHeight,
    stackGap: _stackGap,
    safeBottom: _safeBottom,
    trailingBuffer: trailingBuffer,
  );
}

/// 注入 [FloatingInsetsController] 的 [InheritedNotifier]。
class FloatingInsetsScope extends InheritedNotifier<FloatingInsetsController> {
  const FloatingInsetsScope({
    super.key,
    required FloatingInsetsController controller,
    required super.child,
  }) : super(notifier: controller);

  static FloatingInsetsController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<FloatingInsetsScope>()
      ?.notifier;

  static FloatingInsetsController of(BuildContext context) {
    final controller = maybeOf(context);
    assert(controller != null, 'No FloatingInsetsScope found above context.');
    return controller!;
  }
}

/// 底部留白读取入口。
abstract final class AdaptiveInsets {
  /// 读取 scope 里的控制器算出的底部留白；无 scope 时只返回
  /// `safeBottom + trailingBuffer`（取 MediaQuery 的底部安全区）。
  static double bottom(BuildContext context) {
    final controller = FloatingInsetsScope.maybeOf(context);
    final mediaSafeBottom = MediaQuery.maybePaddingOf(context)?.bottom ?? 0;
    if (controller == null) {
      return mediaSafeBottom + kDefaultTrailingBuffer;
    }
    // 控制器里记录的 safeBottom 是壳层实测值；若壳层未写入，则用 MediaQuery
    // 的安全区兜底，避免少算 Home Indicator。
    final safeBottom = controller.safeBottom > 0
        ? controller.safeBottom
        : mediaSafeBottom;
    return computeBottomInset(
      miniPlayerHeight: controller.miniPlayerHeight,
      navHeight: controller.navHeight,
      stackGap: controller.stackGap,
      safeBottom: safeBottom,
      trailingBuffer: controller.trailingBuffer,
    );
  }
}
