import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  group('resolveTier', () {
    final cases = <String, (TierInput, DeviceTier)>{
      'Android 手机竖屏': (
        const TierInput(
          width: 390,
          shortestSide: 390,
          platform: PlatformClass.android,
        ),
        DeviceTier.mobile,
      ),
      'Android 手机横屏（宽 800、短边 390 仍 mobile）': (
        const TierInput(
          width: 800,
          shortestSide: 390,
          platform: PlatformClass.android,
        ),
        DeviceTier.mobile,
      ),
      'iOS 手机横屏': (
        const TierInput(
          width: 844,
          shortestSide: 390,
          platform: PlatformClass.iOS,
        ),
        DeviceTier.mobile,
      ),
      'Android 平板（sw600）': (
        const TierInput(
          width: 800,
          shortestSide: 600,
          platform: PlatformClass.android,
        ),
        DeviceTier.tablet,
      ),
      'iPad 竖屏': (
        const TierInput(
          width: 768,
          shortestSide: 768,
          platform: PlatformClass.iOS,
        ),
        DeviceTier.tablet,
      ),
      'iPad 横屏': (
        const TierInput(
          width: 1024,
          shortestSide: 768,
          platform: PlatformClass.iOS,
        ),
        DeviceTier.tablet,
      ),
      'Windows 窄窗 500 仍 desktop': (
        const TierInput(
          width: 500,
          shortestSide: 500,
          platform: PlatformClass.windows,
        ),
        DeviceTier.desktop,
      ),
      'macOS': (
        const TierInput(
          width: 1440,
          shortestSide: 900,
          platform: PlatformClass.macOS,
        ),
        DeviceTier.desktop,
      ),
      'Linux': (
        const TierInput(
          width: 400,
          shortestSide: 400,
          platform: PlatformClass.linux,
        ),
        DeviceTier.desktop,
      ),
      'web 未知平台宽 1300 → desktop': (
        const TierInput(
          width: 1300,
          shortestSide: 800,
          platform: PlatformClass.web,
        ),
        DeviceTier.desktop,
      ),
      'web 未知平台宽 1200 边界 → desktop': (
        const TierInput(
          width: 1200,
          shortestSide: 800,
          platform: PlatformClass.web,
        ),
        DeviceTier.desktop,
      ),
      'web 未知平台宽 900 → tablet': (
        const TierInput(
          width: 900,
          shortestSide: 800,
          platform: PlatformClass.web,
        ),
        DeviceTier.tablet,
      ),
      'web 未知平台宽 600 边界 → tablet': (
        const TierInput(
          width: 600,
          shortestSide: 600,
          platform: PlatformClass.web,
        ),
        DeviceTier.tablet,
      ),
      'web 未知平台宽 599 → mobile': (
        const TierInput(
          width: 599,
          shortestSide: 599,
          platform: PlatformClass.web,
        ),
        DeviceTier.mobile,
      ),
      'fuchsia 未知平台宽 700 → tablet': (
        const TierInput(
          width: 700,
          shortestSide: 700,
          platform: PlatformClass.fuchsia,
        ),
        DeviceTier.tablet,
      ),
      'isTv=true 压过桌面平台': (
        const TierInput(
          width: 1920,
          shortestSide: 1080,
          platform: PlatformClass.android,
          isTv: true,
        ),
        DeviceTier.tv,
      ),
      'isTv=true 压过 Windows': (
        const TierInput(
          width: 1920,
          shortestSide: 1080,
          platform: PlatformClass.windows,
          isTv: true,
        ),
        DeviceTier.tv,
      ),
      '短边 599 的手机仍 mobile': (
        const TierInput(
          width: 599,
          shortestSide: 599,
          platform: PlatformClass.android,
        ),
        DeviceTier.mobile,
      ),
    };

    cases.forEach((name, entry) {
      test(name, () {
        expect(resolveTier(entry.$1), entry.$2);
      });
    });
  });

  test('platformClassOf 映射全部 TargetPlatform', () {
    expect(platformClassOf(TargetPlatform.android), PlatformClass.android);
    expect(platformClassOf(TargetPlatform.iOS), PlatformClass.iOS);
    expect(platformClassOf(TargetPlatform.windows), PlatformClass.windows);
    expect(platformClassOf(TargetPlatform.macOS), PlatformClass.macOS);
    expect(platformClassOf(TargetPlatform.linux), PlatformClass.linux);
    expect(platformClassOf(TargetPlatform.fuchsia), PlatformClass.fuchsia);
  });
}
