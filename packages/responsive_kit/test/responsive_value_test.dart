import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  Widget host({
    DeviceTier? tier,
    WidthBand? band,
    required WidgetBuilder child,
  }) {
    return MaterialApp(
      home: ResponsiveScope(
        tierOverride: tier,
        bandOverride: band,
        child: Builder(builder: child),
      ),
    );
  }

  testWidgets('ResponsiveValue.tier 按 tier 解析', (tester) async {
    final value = ResponsiveValue<String>.tier(
      mobile: 'm',
      tablet: 't',
      desktop: 'd',
      tv: 'v',
    );
    for (final (tier, expected) in [
      (DeviceTier.mobile, 'm'),
      (DeviceTier.tablet, 't'),
      (DeviceTier.desktop, 'd'),
      (DeviceTier.tv, 'v'),
    ]) {
      late String result;
      await tester.pumpWidget(
        host(
          tier: tier,
          child: (context) {
            result = value.resolveTier(context);
            return const SizedBox.shrink();
          },
        ),
      );
      expect(result, expected);
    }
  });

  testWidgets('ResponsiveValue.band 按 band 解析', (tester) async {
    final value = ResponsiveValue<int>.band(xs: 3, sm: 4, md: 5, lg: 6);
    for (final (band, expected) in [
      (WidthBand.xs, 3),
      (WidthBand.sm, 4),
      (WidthBand.md, 5),
      (WidthBand.lg, 6),
    ]) {
      late int result;
      await tester.pumpWidget(
        host(
          band: band,
          child: (context) {
            result = value.resolveBand(context);
            return const SizedBox.shrink();
          },
        ),
      );
      expect(result, expected);
    }
  });

  testWidgets('错误构造的解析方法抛 StateError', (tester) async {
    final byTier = ResponsiveValue<int>.tier(
      mobile: 1,
      tablet: 2,
      desktop: 3,
      tv: 4,
    );
    final byBand = ResponsiveValue<int>.band(xs: 1, sm: 2, md: 3, lg: 4);
    await tester.pumpWidget(
      host(
        child: (context) {
          expect(() => byTier.resolveBand(context), throwsStateError);
          expect(() => byBand.resolveTier(context), throwsStateError);
          return const SizedBox.shrink();
        },
      ),
    );
  });
}
