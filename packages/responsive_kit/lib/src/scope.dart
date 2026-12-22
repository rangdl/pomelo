import 'band.dart';
import 'config.dart';
import 'context.dart';
import 'tier.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 宿主注入的 TV 检测器；v1 默认恒为 false，后期接 Android TV 时替换。
typedef TvDetector = bool Function();

/// 注入响应式配置、测试覆盖与 TV 检测。
///
/// 无覆盖时的计算规则：
/// - `tier`：`MediaQuery.sizeOf` 的宽与短边 + `defaultTargetPlatform` + [tvDetector]；
/// - `band`：`MediaQuery.sizeOf` 的宽高 + [config] 的断点（高度不足时降为 `xs`）。
///
/// [tierOverride] / [bandOverride] 用于测试与预览强制指定分级/档位。
class ResponsiveScope extends InheritedWidget {
  const ResponsiveScope({
    super.key,
    this.config = const ResponsiveConfig(),
    this.tierOverride,
    this.bandOverride,
    this.tvDetector,
    required super.child,
  });

  final ResponsiveConfig config;
  final DeviceTier? tierOverride;
  final WidthBand? bandOverride;

  /// TV 检测回调，默认返回 false。
  final TvDetector? tvDetector;

  /// 查找最近的作用域；不存在返回 null（此时 `context.metrics` 会现场计算）。
  static ResponsiveScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ResponsiveScope>();

  /// 查找最近的作用域；不存在时抛错。
  static ResponsiveScope of(BuildContext context) {
    final scope = maybeOf(context);
    assert(scope != null, 'No ResponsiveScope found above this context.');
    return scope!;
  }

  /// 按当前 MediaQuery / 平台计算 tier（已应用 [tierOverride]）。
  DeviceTier resolveCurrentTier(BuildContext context) {
    final override = tierOverride;
    if (override != null) return override;
    final size = MediaQuery.sizeOf(context);
    return resolveTier(
      TierInput(
        width: size.width,
        shortestSide: size.shortestSide,
        platform: platformClassOf(defaultTargetPlatform),
        isTv: tvDetector?.call() ?? false,
      ),
    );
  }

  /// 按当前宽高计算 band（已应用 [bandOverride]）。
  WidthBand resolveCurrentBand(BuildContext context) {
    final override = bandOverride;
    if (override != null) return override;
    final size = MediaQuery.sizeOf(context);
    return resolveBand(size.width, config.breakpoints, height: size.height);
  }

  ResponsiveMetrics computeMetrics(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final mq = MediaQuery.of(context);
    return ResponsiveMetrics(
      tier: resolveCurrentTier(context),
      band: resolveCurrentBand(context),
      width: size.width,
      height: size.height,
      shortestSide: size.shortestSide,
      orientation: mq.orientation,
      textScale: mq.textScaler.scale(14) / 14,
    );
  }

  @override
  bool updateShouldNotify(ResponsiveScope oldWidget) =>
      oldWidget.config != config ||
      oldWidget.tierOverride != tierOverride ||
      oldWidget.bandOverride != bandOverride ||
      oldWidget.tvDetector != tvDetector;
}
