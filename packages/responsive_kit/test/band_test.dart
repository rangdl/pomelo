import 'package:flutter/material.dart';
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

  group('高度降级', () {
    const bp = ResponsiveBreakpoints();

    test('height 479 → xs', () {
      expect(resolveBand(1280, bp, height: 479), WidthBand.xs);
      expect(resolveBand(915, bp, height: 479), WidthBand.xs);
    });

    test('height 480 按宽度落档', () {
      expect(resolveBand(915, bp, height: 480), WidthBand.md);
      expect(resolveBand(500, bp, height: 480), WidthBand.xs);
      expect(resolveBand(1280, bp, height: 480), WidthBand.lg);
    });

    test('常见窗口尺寸', () {
      expect(resolveBand(915, bp, height: 412), WidthBand.xs);
      expect(resolveBand(1280, bp, height: 800), WidthBand.lg);
      expect(resolveBand(768, bp, height: 1024), WidthBand.sm);
    });

    test('自定义 compactHeight', () {
      const custom = ResponsiveBreakpoints(compactHeight: 600);
      expect(custom.compactHeight, 600);
      expect(resolveBand(1280, custom, height: 599), WidthBand.xs);
      expect(resolveBand(1280, custom, height: 600), WidthBand.lg);
      expect(custom == const ResponsiveBreakpoints(), isFalse);
      expect(
        custom.hashCode == const ResponsiveBreakpoints().hashCode,
        isFalse,
      );
      expect(custom.toString(), contains('compactHeight: 600.0'));
    });

    test('默认 compactHeight 为 480', () {
      expect(bp.compactHeight, 480);
    });
  });

  group('bandForSize', () {
    testWidgets('无 scope 时按宽高落档', (tester) async {
      late WidthBand landscape;
      late WidthBand desktop;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(915, 412)),
          child: Builder(
            builder: (context) {
              landscape = context.bandForSize(const Size(915, 412));
              desktop = context.bandForSize(const Size(1280, 800));
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(landscape, WidthBand.xs);
      expect(desktop, WidthBand.lg);
    });

    testWidgets('尊重 scope 的断点与 bandOverride', (tester) async {
      late WidthBand customBreakpoints;
      late WidthBand overridden;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(1280, 550)),
          child: ResponsiveScope(
            config: const ResponsiveConfig(
              breakpoints: ResponsiveBreakpoints(compactHeight: 600),
            ),
            child: Builder(
              builder: (context) {
                customBreakpoints = context.bandForSize(const Size(1280, 550));
                return ResponsiveScope(
                  bandOverride: WidthBand.md,
                  child: Builder(
                    builder: (context) {
                      overridden = context.bandForSize(const Size(1280, 550));
                      return const SizedBox.shrink();
                    },
                  ),
                );
              },
            ),
          ),
        ),
      );
      expect(customBreakpoints, WidthBand.xs);
      expect(overridden, WidthBand.md);
    });

    testWidgets('bandForWidth 仍只按宽度', (tester) async {
      late WidthBand band;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(915, 412)),
          child: Builder(
            builder: (context) {
              band = context.bandForWidth(915);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(band, WidthBand.md);
    });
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
