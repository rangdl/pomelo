import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  group('computeBottomInset', () {
    test('无浮层：只留安全区 + 缓冲', () {
      expect(
        computeBottomInset(
          miniPlayerHeight: 0,
          navHeight: 0,
          stackGap: 8,
          safeBottom: 34,
        ),
        34 + 12,
      );
    });

    test('有播放无导航', () {
      expect(
        computeBottomInset(
          miniPlayerHeight: 62,
          navHeight: 0,
          stackGap: 8,
          safeBottom: 34,
        ),
        62 + 8 + 34 + 12,
      );
    });

    test('有播放 + 导航', () {
      expect(
        computeBottomInset(
          miniPlayerHeight: 62,
          navHeight: 64,
          stackGap: 8,
          safeBottom: 34,
        ),
        62 + 64 + 8 + 34 + 12,
      );
    });

    test('gap 不重复：浮层为 0 不占 gap', () {
      expect(
        computeBottomInset(
          miniPlayerHeight: 50,
          navHeight: 0,
          stackGap: 10,
          safeBottom: 0,
        ),
        50 + 10 + 12,
      );
    });

    test('自定义 trailingBuffer', () {
      expect(
        computeBottomInset(
          miniPlayerHeight: 0,
          navHeight: 0,
          stackGap: 8,
          safeBottom: 20,
          trailingBuffer: 4,
        ),
        24,
      );
    });
  });

  group('FloatingInsetsController', () {
    test('setter 更新并通知', () {
      final c = FloatingInsetsController();
      var notified = 0;
      c.addListener(() => notified++);
      c.miniPlayerHeight = 62;
      c.navHeight = 64;
      c.stackGap = 10;
      c.safeBottom = 34;
      expect(notified, 4);
      expect(c.miniPlayerHeight, 62);
      expect(c.navHeight, 64);
      expect(c.stackGap, 10);
      expect(c.safeBottom, 34);
      expect(c.trailingBuffer, 12);
      expect(c.bottomInset, 62 + 64 + 10 + 34 + 12);
    });

    test('相同值不重复通知', () {
      final c = FloatingInsetsController();
      var notified = 0;
      c.addListener(() => notified++);
      c.miniPlayerHeight = 0;
      expect(notified, 0);
    });
  });

  testWidgets('AdaptiveInsets.bottom 无 scope 返回 safeBottom + 缓冲', (
    tester,
  ) async {
    late double inset;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(padding: EdgeInsets.only(bottom: 24)),
        child: Builder(
          builder: (context) {
            inset = AdaptiveInsets.bottom(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(inset, 24 + 12);
  });

  testWidgets('AdaptiveInsets.bottom 读取 scope 控制器', (tester) async {
    final controller = FloatingInsetsController(
      miniPlayerHeight: 62,
      navHeight: 64,
      stackGap: 8,
      safeBottom: 34,
    );
    late double inset;
    await tester.pumpWidget(
      FloatingInsetsScope(
        controller: controller,
        child: Builder(
          builder: (context) {
            inset = AdaptiveInsets.bottom(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(inset, 62 + 64 + 8 + 34 + 12);

    controller.navHeight = 0;
    await tester.pumpWidget(
      FloatingInsetsScope(
        controller: controller,
        child: Builder(
          builder: (context) {
            inset = AdaptiveInsets.bottom(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(inset, 62 + 8 + 34 + 12);
  });
}
