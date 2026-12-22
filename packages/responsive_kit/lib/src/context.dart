import 'band.dart';
import 'config.dart';
import 'scope.dart';
import 'tier.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 当前窗口的响应式度量快照。
@immutable
class ResponsiveMetrics {
  const ResponsiveMetrics({
    required this.tier,
    required this.band,
    required this.width,
    this.height = double.infinity,
    required this.shortestSide,
    required this.orientation,
    required this.textScale,
  });

  /// 交互分级。
  final DeviceTier tier;

  /// 布局宽度档。
  final WidthBand band;

  /// 窗口宽度（逻辑像素）。
  final double width;

  /// 窗口高度（逻辑像素）；未提供时默认为 `double.infinity`。
  final double height;

  /// 设备最短边（逻辑像素）。
  final double shortestSide;

  /// 当前方向（由 MediaQuery 给出）。
  final Orientation orientation;

  /// 文本缩放倍数（`textScaler.scale(14) / 14`）。
  final double textScale;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResponsiveMetrics &&
          other.tier == tier &&
          other.band == band &&
          other.width == width &&
          other.height == height &&
          other.shortestSide == shortestSide &&
          other.orientation == orientation &&
          other.textScale == textScale;

  @override
  int get hashCode => Object.hash(
    tier,
    band,
    width,
    height,
    shortestSide,
    orientation,
    textScale,
  );

  @override
  String toString() =>
      'ResponsiveMetrics(tier: $tier, band: $band, width: $width, '
      'height: $height, shortestSide: $shortestSide, '
      'orientation: $orientation, textScale: $textScale)';
}

/// 从 `BuildContext` 读取响应式度量。
///
/// 有 `ResponsiveScope` 时走它的配置与覆盖；没有 scope 时按
/// `MediaQuery.sizeOf` / `defaultTargetPlatform` 现场计算，保证框架组件
/// 在未装配 scope 的测试或早期启动阶段也能工作。
///
/// 注意：bare fallback 路径订阅 `MediaQuery.sizeOf(context)`，所以窗口尺寸
/// 变化时依赖它的组件会重建。
extension ResponsiveContext on BuildContext {
  ResponsiveMetrics get metrics {
    final scope = ResponsiveScope.maybeOf(this);
    if (scope != null) return scope.computeMetrics(this);
    final size = MediaQuery.sizeOf(this);
    final mq = MediaQuery.of(this);
    return ResponsiveMetrics(
      tier: resolveTier(
        TierInput(
          width: size.width,
          shortestSide: size.shortestSide,
          platform: platformClassOf(defaultTargetPlatform),
        ),
      ),
      band: resolveBand(
        size.width,
        const ResponsiveBreakpoints(),
        height: size.height,
      ),
      width: size.width,
      height: size.height,
      shortestSide: size.shortestSide,
      orientation: mq.orientation,
      textScale: mq.textScaler.scale(14) / 14,
    );
  }

  DeviceTier get tier => metrics.tier;

  WidthBand get band => metrics.band;

  bool get isMobile => tier == DeviceTier.mobile;

  bool get isTablet => tier == DeviceTier.tablet;

  bool get isDesktop => tier == DeviceTier.desktop;

  bool get isTv => tier == DeviceTier.tv;

  /// 当前生效的配置（有 scope 用它的，无 scope 用默认配置）。
  ResponsiveConfig get responsiveConfig =>
      ResponsiveScope.maybeOf(this)?.config ?? const ResponsiveConfig();

  /// 宽布局：band 为 md 或 lg。
  bool get isWideLayout => band == WidthBand.md || band == WidthBand.lg;

  /// 按给定的局部宽度（如 `LayoutBuilder` 的约束宽度）落档。
  ///
  /// 局部布局约束通常没有高度信息，因此这里只按宽度判定。
  /// 有 `ResponsiveScope.bandOverride` 时覆盖优先（测试强制指定）；
  /// 否则使用 scope 配置的断点，无 scope 用默认断点。
  WidthBand bandForWidth(double width) {
    final scope = ResponsiveScope.maybeOf(this);
    final override = scope?.bandOverride;
    if (override != null) return override;
    return resolveBand(
      width,
      scope?.config.breakpoints ?? const ResponsiveBreakpoints(),
    );
  }

  /// 按给定的窗口尺寸落档（同时考虑宽与高）。
  ///
  /// 与 [bandForWidth] 一致，尊重 `ResponsiveScope.bandOverride` 与
  /// scope 配置的断点；无 scope 用默认断点。
  WidthBand bandForSize(Size size) {
    final scope = ResponsiveScope.maybeOf(this);
    final override = scope?.bandOverride;
    if (override != null) return override;
    return resolveBand(
      size.width,
      scope?.config.breakpoints ?? const ResponsiveBreakpoints(),
      height: size.height,
    );
  }
}
