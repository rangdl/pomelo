import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  testWidgets('无 scope 时按 MediaQuery 现场计算 tier 与 band', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    late DeviceTier tier;
    late WidthBand band;
    late bool mobile;
    late bool wide;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            tier = context.tier;
            band = context.band;
            mobile = context.isMobile;
            wide = context.isWideLayout;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(band, WidthBand.xs);
    expect(wide, isFalse);
    // 默认测试平台是 android，短边 390 → mobile。
    expect(tier, DeviceTier.mobile);
    expect(mobile, isTrue);
  });

  testWidgets('ResponsiveScope 覆盖 tier/band 生效', (tester) async {
    late ResponsiveMetrics metrics;
    late bool desktop;
    late bool wide;
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          tierOverride: DeviceTier.desktop,
          bandOverride: WidthBand.lg,
          child: Builder(
            builder: (context) {
              metrics = context.metrics;
              desktop = context.isDesktop;
              wide = context.isWideLayout;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(metrics.tier, DeviceTier.desktop);
    expect(metrics.band, WidthBand.lg);
    expect(desktop, isTrue);
    expect(wide, isTrue);
  });

  testWidgets('scope config 断点影响无 bandOverride 时的 band', (tester) async {
    tester.view.physicalSize = const Size(700, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    late WidthBand band;
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          config: const ResponsiveConfig(
            breakpoints: ResponsiveBreakpoints(sm: 800, md: 900, lg: 1000),
          ),
          child: Builder(
            builder: (context) {
              band = context.band;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(band, WidthBand.xs);
  });

  testWidgets('TierBuilder / BandBuilder / ResponsiveBuilder 输出', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final seenTier = <DeviceTier>[];
    final seenBand = <WidthBand>[];
    final seenCombo = <(DeviceTier, WidthBand)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          tierOverride: DeviceTier.tablet,
          child: Column(
            children: [
              TierBuilder(
                builder: (context, tier) {
                  seenTier.add(tier);
                  return const SizedBox.shrink();
                },
              ),
              BandBuilder(
                builder: (context, band) {
                  seenBand.add(band);
                  return const SizedBox.shrink();
                },
              ),
              SizedBox(
                width: 900,
                child: ResponsiveBuilder(
                  builder: (context, tier, band) {
                    seenCombo.add((tier, band));
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(seenTier.single, DeviceTier.tablet);
    expect(seenBand.single, WidthBand.md);
    expect(seenCombo.single, (DeviceTier.tablet, WidthBand.md));
  });

  testWidgets('BandBuilder / ResponsiveBuilder 按窗口高度做降级', (tester) async {
    tester.view.physicalSize = const Size(915, 412);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    late WidthBand bandFromBuilder;
    late WidthBand bandFromResponsive;
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          child: Column(
            children: [
              SizedBox(
                width: 915,
                child: BandBuilder(
                  builder: (context, band) {
                    bandFromBuilder = band;
                    return const SizedBox.shrink();
                  },
                ),
              ),
              SizedBox(
                width: 915,
                child: ResponsiveBuilder(
                  builder: (context, tier, band) {
                    bandFromResponsive = band;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(bandFromBuilder, WidthBand.xs);
    expect(bandFromResponsive, WidthBand.xs);
  });
}
