import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

Widget _host({DeviceTier? tier, WidthBand? band, required Widget child}) {
  return MaterialApp(
    home: ResponsiveScope(tierOverride: tier, bandOverride: band, child: child),
  );
}

void main() {
  testWidgets('AdaptiveGrid.columns 各 band 默认列数', (tester) async {
    for (final (band, expected) in [
      (WidthBand.xs, 3),
      (WidthBand.sm, 4),
      (WidthBand.md, 5),
      (WidthBand.lg, 6),
    ]) {
      late int columns;
      await tester.pumpWidget(
        _host(
          band: band,
          child: Builder(
            builder: (context) {
              columns = AdaptiveGrid.columns(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(columns, expected, reason: 'band=$band');
    }
  });

  testWidgets('AdaptiveGrid 读取 ResponsiveConfig 覆盖', (tester) async {
    late int columns;
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          bandOverride: WidthBand.md,
          config: const ResponsiveConfig(
            gridColumns: {
              WidthBand.xs: 2,
              WidthBand.sm: 3,
              WidthBand.md: 7,
              WidthBand.lg: 8,
            },
          ),
          child: Builder(
            builder: (context) {
              columns = AdaptiveGrid.columns(context);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(columns, 7);
  });

  testWidgets('AdaptiveGrid.delegate 使用 columns 与默认间距 12', (tester) async {
    late SliverGridDelegateWithFixedCrossAxisCount delegate;
    await tester.pumpWidget(
      _host(
        band: WidthBand.sm,
        child: Builder(
          builder: (context) {
            delegate = AdaptiveGrid.delegate(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(delegate.crossAxisCount, 4);
    expect(delegate.mainAxisSpacing, 12);
    expect(delegate.crossAxisSpacing, 12);
    expect(delegate.childAspectRatio, 1);
  });
}
