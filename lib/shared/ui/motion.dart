import 'package:flutter/material.dart';

/// Pomelo 动效令牌:全应用唯一的动画时长与曲线来源。
///
/// 与 `docs/responsive-ui-spec.md` §7.11 对应。UI 层做动画(隐式动画、路由转场、
/// 动画控制器)统一用这里的时长与曲线,禁止在页面里写死
/// `Duration(milliseconds: ...)` 字面量(由 `test/architecture/ui_rules_test.dart`
/// 守卫)。
///
/// 两种用法:
/// - 能拿到 `BuildContext` 的地方(隐式动画、`showGeneralDialog` 的
///   `transitionDuration`、路由转场等)用 [AppMotion.of] 包一层,
///   系统开启「减少动画」(`MediaQuery.disableAnimations`) 时自动归零;
/// - 拿不到 `context` 的地方(如 `initState` 里创建的 `AnimationController`)
///   在行为触发处用 [AppMotion.reduced] 判断,直接跳到静止帧或跳过动画。
///
/// 例外:用户可调风格预设 `NavAnimationStyle` 的 5 档时长保留在
/// `shared/layout/nav_bar_capsule.dart`;歌词/进度/轮询等数据驱动时长、
/// debounce 与计时器不属于动效令牌,不迁入此处。
abstract final class AppMotion {
  /// 按压反馈。
  static const press = Duration(milliseconds: 90);

  /// 淡入淡出、图标切换。
  static const quick = Duration(milliseconds: 160);

  /// 小块展开、列表进出。
  static const standard = Duration(milliseconds: 240);

  /// 侧栏/胶囊变形、路由推入。
  static const emphasized = Duration(milliseconds: 320);

  /// 弹层进(比出慢一些,进场要稳)。
  static const sheetIn = Duration(milliseconds: 320);

  /// 弹层出(快于进,退场要利落)。
  static const sheetOut = Duration(milliseconds: 220);

  /// 默认缓出曲线:大多数显隐、位移过渡。
  static const standardCurve = Curves.easeOutCubic;

  /// 系统是否开启「减少动画」。
  ///
  /// 用于拿不到合适 `context` 的时机(如 `initState` 创建的控制器),
  /// 在触发动画处判断是否直接跳到静止帧。
  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// 按系统「减少动画」设置调整时长:开启时归零,否则原样返回 [duration]。
  ///
  /// 直接传入 `AppMotion.standard` 这类常量,让调用处显式声明意图:
  /// `duration: AppMotion.of(context, AppMotion.quick)`。
  static Duration of(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}
