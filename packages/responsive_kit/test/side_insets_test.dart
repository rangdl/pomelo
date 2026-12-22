import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  group('sideInsetFor', () {
    test('左 36 右 0 → 36', () {
      expect(sideInsetFor(const EdgeInsets.only(left: 36)), 36);
    });

    test('左 48 右 36 → 48', () {
      expect(sideInsetFor(const EdgeInsets.only(left: 48, right: 36)), 48);
    });

    test('无 inset → 0', () {
      expect(sideInsetFor(EdgeInsets.zero), 0);
      expect(sideInsetFor(const EdgeInsets.only(top: 24, bottom: 12)), 0);
    });
  });

  group('MirroredSideInsets', () {
    testWidgets('左 36 右 0 → MediaQuery.paddingOf 左右均为 36', (tester) async {
      late EdgeInsets padding;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(915, 412),
            padding: EdgeInsets.only(left: 36, top: 8, bottom: 12),
            viewPadding: EdgeInsets.only(left: 36, top: 8, bottom: 12),
            systemGestureInsets: EdgeInsets.only(left: 36, bottom: 16),
          ),
          child: MirroredSideInsets(
            child: Builder(
              builder: (context) {
                padding = MediaQuery.paddingOf(context);
                final viewPadding = MediaQuery.viewPaddingOf(context);
                final gesture = MediaQuery.systemGestureInsetsOf(context);
                expect(viewPadding.left, 36);
                expect(viewPadding.right, 36);
                expect(gesture.left, 36);
                expect(gesture.right, 36);
                expect(MediaQuery.viewInsetsOf(context), EdgeInsets.zero);
                expect(MediaQuery.sizeOf(context), const Size(915, 412));
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      expect(padding.left, 36);
      expect(padding.right, 36);
      expect(padding.top, 8);
      expect(padding.bottom, 12);
    });

    testWidgets('左 48 右 36 → 两侧 48', (tester) async {
      late EdgeInsets padding;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(915, 412),
            padding: EdgeInsets.only(left: 48, right: 36),
          ),
          child: MirroredSideInsets(
            child: Builder(
              builder: (context) {
                padding = MediaQuery.paddingOf(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      expect(padding.left, 48);
      expect(padding.right, 48);
    });

    testWidgets('无 inset 时两侧为 0', (tester) async {
      late EdgeInsets padding;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(390, 844)),
          child: MirroredSideInsets(
            child: Builder(
              builder: (context) {
                padding = MediaQuery.paddingOf(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      expect(padding.left, 0);
      expect(padding.right, 0);
    });
  });

  group('SideSafeArea', () {
    testWidgets('两侧留出镜像 inset 并清除后代横向 padding', (tester) async {
      late EdgeInsets childPadding;
      late Size childSize;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 300),
            padding: EdgeInsets.only(left: 36, top: 8, bottom: 12),
          ),
          child: SideSafeArea(
            child: Builder(
              builder: (context) {
                childPadding = MediaQuery.paddingOf(context);
                childSize = MediaQuery.sizeOf(context);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );
      expect(childPadding.left, 0);
      expect(childPadding.right, 0);
      expect(childPadding.top, 8);
      expect(childPadding.bottom, 12);
      expect(childSize, const Size(328, 300));
      final padding = tester.widget<Padding>(find.byType(Padding).first);
      expect(padding.padding, const EdgeInsets.symmetric(horizontal: 36));
    });
  });

  testWidgets('SideSafeArea 后代按扣除留边后的内容宽度判定 band', (tester) async {
    late WidthBand outsideBand;
    late WidthBand insideBand;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(1280, 800),
          padding: EdgeInsets.only(left: 100, right: 100),
        ),
        child: Builder(
          builder: (context) {
            outsideBand = context.band;
            return SideSafeArea(
              child: Builder(
                builder: (context) {
                  insideBand = context.band;
                  return const SizedBox.expand();
                },
              ),
            );
          },
        ),
      ),
    );
    expect(outsideBand, WidthBand.lg);
    expect(insideBand, WidthBand.md);
  });
}
