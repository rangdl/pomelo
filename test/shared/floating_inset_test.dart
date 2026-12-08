import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/layout/window_class.dart';
import 'package:pomelo/shared/ui/page_bottom_inset.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 底部留白必须随导航胶囊高度变化，且只在真正显示浮层时留空间。
///
/// 之前各页面各写各的：多数写死 150，日志页用 16，导致有的页面底部一大片
/// 空白、有的最后一行滚不出来。这里钉住统一后的规则。
///
/// 安全区**必须计入**：留白是相对屏幕底部算的，浮层（含它内部 SafeArea 抬起
/// 的 Home Indicator 区域）一起占掉了屏幕底部那一段。少算会表现为「滚到底时
/// 最后一段被导航胶囊盖住、留白像被吃掉了」。
void main() {
  test('留白随导航胶囊高度递增', () {
    expect(
      bottomInsetFor(
        navHeight: 96,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 0,
      ),
      greaterThan(
        bottomInsetFor(
          navHeight: 48,
          hasNavigation: true,
          hasMiniPlayer: true,
          safeBottom: 0,
        ),
      ),
    );
  });

  test('一级页面留白 = 播放条 + 间距 + (导航胶囊 + 安全区) + 间距 + 余量', () {
    const nav = 60.0;
    const safe = 34.0;
    expect(
      bottomInsetFor(
        navHeight: nav,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: safe,
      ),
      AppSpacing.miniPlayerHeight +
          AppSpacing.floatingStackGap +
          nav +
          safe +
          AppSpacing.floatingStackGap +
          AppSpacing.md,
    );
  });

  test('安全区计入留白（否则最后一段被 Home Indicator 区域盖住）', () {
    final withoutSafe = bottomInsetFor(
      navHeight: 48,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: 0,
    );
    final withSafe = bottomInsetFor(
      navHeight: 48,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: 34,
    );
    expect(withSafe - withoutSafe, 34);
  });

  test('二级页面不为导航胶囊留空间，但安全区仍计入', () {
    const safe = 34.0;
    final secondary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: false,
      hasMiniPlayer: true,
      safeBottom: safe,
    );
    final primary = bottomInsetFor(
      navHeight: 48,
      hasNavigation: true,
      hasMiniPlayer: true,
      safeBottom: safe,
    );
    expect(secondary, lessThan(primary));
    expect(
      secondary,
      // 独立浮层（aboveNavigation: false）自己也带 SafeArea，同样占掉安全区。
      AppSpacing.miniPlayerHeight +
          AppSpacing.floatingStackGap +
          safe +
          AppSpacing.md,
    );
  });

  test('没有正在播放的曲目时不留播放胶囊的空间', () {
    expect(
      bottomInsetFor(
        navHeight: 0,
        hasNavigation: false,
        hasMiniPlayer: false,
        safeBottom: 0,
      ),
      AppSpacing.md,
    );
  });

  test('iPhone 上默认导航高度的一级页面留白约为 172', () {
    // 62 播放条 + 8 间距 + (48 导航 + 34 安全区) + 8 间距 + 12 余量 = 172。
    // 这个值要能盖住浮层实际占用的高度，再小就会在滚到底时露出问题。
    expect(
      bottomInsetFor(
        navHeight: 48,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 34,
      ),
      closeTo(172, 0.001),
    );
  });

  group('桌面端（宽屏）与移动端留白分开算', () {
    test('只有 compact 窗口才有底部导航胶囊', () {
      expect(
        showsBottomNavBar(
          hasNavigation: true,
          windowClass: WindowClass.compact,
        ),
        isTrue,
      );
      // medium / expanded 的导航在左侧侧栏，屏幕底部没有胶囊。
      expect(
        showsBottomNavBar(hasNavigation: true, windowClass: WindowClass.medium),
        isFalse,
      );
      expect(
        showsBottomNavBar(
          hasNavigation: true,
          windowClass: WindowClass.expanded,
        ),
        isFalse,
      );
      // 二级页面本来就没有底部导航。
      expect(
        showsBottomNavBar(
          hasNavigation: false,
          windowClass: WindowClass.compact,
        ),
        isFalse,
      );
    });

    test('桌面端一级页面不留导航胶囊的空间，也不留安全区', () {
      // 桌面窗口没有 Home Indicator：安全区为 0，导航在左侧。
      expect(
        bottomInsetFor(
          navHeight: 0,
          hasNavigation: false,
          hasMiniPlayer: true,
          safeBottom: 0,
        ),
        AppSpacing.miniPlayerHeight +
            AppSpacing.floatingStackGap +
            AppSpacing.md,
      );
    });

    test('同一窗口下桌面端留白比移动端小（少导航胶囊 + 少安全区）', () {
      const nav = 48.0;
      final mobile = bottomInsetFor(
        navHeight: nav,
        hasNavigation: true,
        hasMiniPlayer: true,
        safeBottom: 34,
      );
      final desktop = bottomInsetFor(
        navHeight: 0,
        hasNavigation: false,
        hasMiniPlayer: true,
        safeBottom: 0,
      );
      expect(desktop, lessThan(mobile));
      // 差值 = 导航胶囊高度 + 两个间距里被省掉的一个 + 安全区。
      expect(mobile - desktop, nav + AppSpacing.floatingStackGap + 34);
    });
  });

  group('pageBottomPadding 按真实窗口宽度判定（页面不用自己判断断点）', () {
    /// 在指定窗口尺寸下调用一次 pageBottomPadding，返回算出的留白。
    Future<double> measure(
      WidgetTester tester, {
      required double width,
      double safeBottom = 0,
    }) async {
      late double value;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            // MediaQuery 必须放在 MaterialApp 内部：外层的会被它内部的
            // `MediaQuery.fromView` 覆盖掉，测的就不是我们设的尺寸了。
            builder: (context, _) => MediaQuery(
              data: MediaQueryData(
                size: Size(width, 900),
                padding: EdgeInsets.only(bottom: safeBottom),
              ),
              child: Consumer(
                builder: (context, ref, _) {
                  value = pageBottomPadding(context, ref, hasNavigation: true);
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );
      return value;
    }

    testWidgets('手机竖屏（compact）包含导航胶囊与安全区', (tester) async {
      final mobile = await measure(tester, width: 390, safeBottom: 34);
      // 62 播放条 + 8 + (48 导航 + 34 安全区) + 8 + 12。
      expect(mobile, closeTo(172, 0.001));
    });

    testWidgets('桌面窗口（expanded）只留播放胶囊的空间', (tester) async {
      final desktop = await measure(tester, width: 1280);
      // 62 播放条 + 8 + 12，没有导航胶囊、没有安全区。
      expect(
        desktop,
        closeTo(
          AppSpacing.miniPlayerHeight +
              AppSpacing.floatingStackGap +
              AppSpacing.md,
          0.001,
        ),
      );
    });

    testWidgets('同为一级页面，桌面留白比手机少', (tester) async {
      final mobile = await measure(tester, width: 390, safeBottom: 34);
      final desktop = await measure(tester, width: 1280);
      expect(desktop, lessThan(mobile));
    });
  });
}
