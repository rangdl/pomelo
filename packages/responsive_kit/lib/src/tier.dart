import 'package:flutter/foundation.dart';

/// 设备分级：决定交互模型（输入方式、导航形态、弹层形态、热区、焦点）。
///
/// 布局粒度不在这里，见 `WidthBand`。
enum DeviceTier { mobile, tablet, desktop, tv }

/// 平台类别，屏蔽 `dart:io` 与 `defaultTargetPlatform` 的差异。
enum PlatformClass { android, iOS, windows, macOS, linux, web, fuchsia }

/// `resolveTier` 的输入。所有字段显式给出，判定是纯函数。
@immutable
class TierInput {
  const TierInput({
    required this.width,
    required this.shortestSide,
    required this.platform,
    this.isTv = false,
  });

  /// 当前窗口宽度（逻辑像素）。
  final double width;

  /// 设备最短边（逻辑像素）。手机横屏时仍是屏幕短边，所以横屏仍判 mobile。
  final double shortestSide;

  final PlatformClass platform;

  /// 宿主注入（TV 检测器）；v1 恒为 false，TV 检测列为后期补充。
  final bool isTv;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TierInput &&
          other.width == width &&
          other.shortestSide == shortestSide &&
          other.platform == platform &&
          other.isTv == isTv;

  @override
  int get hashCode => Object.hash(width, shortestSide, platform, isTv);

  @override
  String toString() =>
      'TierInput(width: $width, shortestSide: $shortestSide, '
      'platform: $platform, isTv: $isTv)';
}

/// 平板判定的最短边阈值（逻辑像素，等价 Android `sw600dp`）。
const double _tabletShortestSide = 600;

/// 未知平台回退阈值：宽 >= 该值视为桌面。
const double _fallbackDesktopWidth = 1200;

/// 未知平台回退阈值：宽 >= 该值视为平板。
const double _fallbackTabletWidth = 600;

/// 判定设备分级。判定优先级：
///
/// 1. [TierInput.isTv] 为 true → `tv`；
/// 2. 桌面平台（Windows / macOS / Linux）→ `desktop`（窗口拖多窄仍是 desktop）；
/// 3. 移动平台且 `shortestSide >= 600` → `tablet`；
/// 4. 其余移动平台 → `mobile`；
/// 5. 未知平台（web / fuchsia）按宽度回退：
///    `width >= 1200` → desktop，`width >= 600` → tablet，否则 mobile。
DeviceTier resolveTier(TierInput input) {
  if (input.isTv) return DeviceTier.tv;

  switch (input.platform) {
    case PlatformClass.windows:
    case PlatformClass.macOS:
    case PlatformClass.linux:
      return DeviceTier.desktop;
    case PlatformClass.android:
    case PlatformClass.iOS:
      return input.shortestSide >= _tabletShortestSide
          ? DeviceTier.tablet
          : DeviceTier.mobile;
    case PlatformClass.web:
    case PlatformClass.fuchsia:
      if (input.width >= _fallbackDesktopWidth) return DeviceTier.desktop;
      if (input.width >= _fallbackTabletWidth) return DeviceTier.tablet;
      return DeviceTier.mobile;
  }
}

/// 把 Flutter 的 [TargetPlatform] 映射到 [PlatformClass]。
///
/// 仅用于 `ResponsiveScope` 在无覆盖时从 `defaultTargetPlatform` 取值；
/// 页面层不得直接按平台分支。
PlatformClass platformClassOf(TargetPlatform platform) {
  switch (platform) {
    case TargetPlatform.android:
      return PlatformClass.android;
    case TargetPlatform.iOS:
      return PlatformClass.iOS;
    case TargetPlatform.windows:
      return PlatformClass.windows;
    case TargetPlatform.macOS:
      return PlatformClass.macOS;
    case TargetPlatform.linux:
      return PlatformClass.linux;
    case TargetPlatform.fuchsia:
      return PlatformClass.fuchsia;
  }
}
