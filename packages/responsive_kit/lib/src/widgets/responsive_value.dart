import '../band.dart';
import '../context.dart';
import '../tier.dart';

import 'package:flutter/widgets.dart';

/// 一份可按 [DeviceTier] 或 [WidthBand] 解析的响应式取值。
///
/// 两种命名构造二选一使用：
/// `ResponsiveValue<T>.tier(mobile: ..., tablet: ..., desktop: ..., tv: ...)`
/// 或 `ResponsiveValue<T>.band(xs: ..., sm: ..., md: ..., lg: ...)`。
///
/// 只提供了其中一种构造的值，不能调用另一种解析方法（会抛 `StateError`）。
class ResponsiveValue<T> {
  /// 按设备分级取值。
  ResponsiveValue.tier({
    required T mobile,
    required T tablet,
    required T desktop,
    required T tv,
  }) : _byTier = {
         DeviceTier.mobile: mobile,
         DeviceTier.tablet: tablet,
         DeviceTier.desktop: desktop,
         DeviceTier.tv: tv,
       },
       _byBand = null;

  /// 按宽度档取值。
  ResponsiveValue.band({
    required T xs,
    required T sm,
    required T md,
    required T lg,
  }) : _byBand = {
         WidthBand.xs: xs,
         WidthBand.sm: sm,
         WidthBand.md: md,
         WidthBand.lg: lg,
       },
       _byTier = null;

  final Map<DeviceTier, T>? _byTier;
  final Map<WidthBand, T>? _byBand;

  /// 按当前 `context.tier` 解析。
  T resolveTier(BuildContext context) {
    final map = _byTier;
    if (map == null) {
      throw StateError(
        'ResponsiveValue was built with .band(...); use resolveBand(context).',
      );
    }
    return map[context.tier] as T;
  }

  /// 按当前 `context.band` 解析。
  T resolveBand(BuildContext context) {
    final map = _byBand;
    if (map == null) {
      throw StateError(
        'ResponsiveValue was built with .tier(...); use resolveTier(context).',
      );
    }
    return map[context.band] as T;
  }
}
