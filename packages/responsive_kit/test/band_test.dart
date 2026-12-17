import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  group('resolveBand 边界', () {
    const bp = ResponsiveBreakpoints();

    final cases = <double, WidthBand>{
      0: WidthBand.xs,
      599: WidthBand.xs,
      600: WidthBand.sm,
      839: WidthBand.sm,
      840: WidthBand.md,
      1199: WidthBand.md,
      1200: WidthBand.lg,
      2000: WidthBand.lg,
    };
    cases.forEach((width, expected) {
      test('width $width → $expected', () {
        expect(resolveBand(width, bp), expected);
      });
    });

    test('默认阈值常量', () {
      expect(bp.sm, 600);
      expect(bp.md, 840);
      expect(bp.lg, 1200);
    });
  });

  test('自定义阈值', () {
    const bp = ResponsiveBreakpoints(sm: 400, md: 700, lg: 1000);
    expect(resolveBand(399, bp), WidthBand.xs);
    expect(resolveBand(400, bp), WidthBand.sm);
    expect(resolveBand(699, bp), WidthBand.sm);
    expect(resolveBand(700, bp), WidthBand.md);
    expect(resolveBand(999, bp), WidthBand.md);
    expect(resolveBand(1000, bp), WidthBand.lg);
  });

  test('ResponsiveConfig 默认列数与内容限宽', () {
    const config = ResponsiveConfig();
    expect(config.gridColumns[WidthBand.xs], 3);
    expect(config.gridColumns[WidthBand.sm], 4);
    expect(config.gridColumns[WidthBand.md], 5);
    expect(config.gridColumns[WidthBand.lg], 6);
    expect(config.contentMaxWidth(WidthBand.xs), double.infinity);
    expect(config.contentMaxWidth(WidthBand.sm), 720);
    expect(config.contentMaxWidth(WidthBand.md), 960);
    expect(config.contentMaxWidth(WidthBand.lg), 960);
  });
}
