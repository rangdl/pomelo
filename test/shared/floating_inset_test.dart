import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';
import 'package:pomelo/shared/ui/page_bottom_inset.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 底部留白由浮层**实测高度**驱动：只在真正显示浮层时留空间，
/// 间距只加一次，且宽屏没有底部导航胶囊时不计导航高度。
///
/// 安全区**必须计入**：留白是相对屏幕底部算的，浮层（含它内部 SafeArea 抬起
/// 的 Home Indicator 区域）一起占掉了屏幕底部那一段。
void main() {
  group('bottomInsetFromMeasured 纯函数', () {
    test('无浮层只留安全区 + 缓冲', () {
      expect(
        bottomInsetFromMeasured(
          miniPlayerHeight: 0,
          navHeight: 0,
          stackGap: AppSpacing.floatingStackGap,
          safeBottom: 0,
        ),
        AppSpacing.md,
      );
      expect(
        bottomInsetFromMeasured(
          miniPlayerHeight: 0,
          navHeight: 0,
          stackGap: AppSpacing.floatingStackGap,
          safeBottom: 34,
        ),
        34 + AppSpacing.md,
      );
    });

    test('有播放无导航：实测播放高度 + 间距 + 安全区 + 缓冲', () {
      const mini = 70.0;
      const safe = 34.0;
      expect(
        bottomInsetFromMeasured(
          miniPlayerHeight: mini,
          navHeight: 0,
          stackGap: AppSpacing.floatingStackGap,
          safeBottom: safe,
        ),
        mini + AppSpacing.floatingStackGap + safe + AppSpacing.md,
      );
    });

    test('有播放 + 导航：间距只加一次', () {
      const mini = 70.0;
      const nav = 48.0;
      const safe = 34.0;
      expect(
        bottomInsetFromMeasured(
          miniPlayerHeight: mini,
          navHeight: nav,
          stackGap: AppSpacing.floatingStackGap,
          safeBottom: safe,
        ),
        mini + nav + AppSpacing.floatingStackGap + safe + AppSpacing.md,
      );
    });

    test('浮层高度变化时留白同步变化', () {
      final a = bottomInsetFromMeasured(
        miniPlayerHeight: 60,
        navHeight: 48,
        stackGap: AppSpacing.floatingStackGap,
        safeBottom: 0,
      );
      final b = bottomInsetFromMeasured(
        miniPlayerHeight: 80,
        navHeight: 48,
        stackGap: AppSpacing.floatingStackGap,
        safeBottom: 0,
      );
      expect(b - a, 20);
    });

    test('安全区计入留白', () {
      final withoutSafe = bottomInsetFromMeasured(
        miniPlayerHeight: 60,
        navHeight: 48,
        stackGap: AppSpacing.floatingStackGap,
        safeBottom: 0,
      );
      final withSafe = bottomInsetFromMeasured(
        miniPlayerHeight: 60,
        navHeight: 48,
        stackGap: AppSpacing.floatingStackGap,
        safeBottom: 34,
      );
      expect(withSafe - withoutSafe, 34);
    });

    test('bottomInsetFor 委托新公式（含实测迷你高度）', () {
      const mini = 66.0;
      const nav = 60.0;
      const safe = 34.0;
      expect(
        bottomInsetFor(
          navHeight: nav,
          hasNavigation: true,
          hasMiniPlayer: true,
          safeBottom: safe,
          miniPlayerHeight: mini,
        ),
        mini + nav + AppSpacing.floatingStackGap + safe + AppSpacing.md,
      );
    });
  });

  group('宽屏与移动端留白分开算', () {
    test('只有 mobile 设备才有底部导航胶囊', () {
      expect(
        showsBottomNavBar(hasNavigation: true, tier: DeviceTier.mobile),
        isTrue,
      );
      // tablet / desktop 的导航在左侧侧栏，屏幕底部没有胶囊。
      expect(
        showsBottomNavBar(hasNavigation: true, tier: DeviceTier.tablet),
        isFalse,
      );
      expect(
        showsBottomNavBar(hasNavigation: true, tier: DeviceTier.desktop),
        isFalse,
      );
      // 二级页面本来就没有底部导航。
      expect(
        showsBottomNavBar(hasNavigation: false, tier: DeviceTier.mobile),
        isFalse,
      );
    });

    test('宽屏无底部导航：不计 navHeight，且只留安全区 + 缓冲', () {
      expect(
        bottomInsetFromMeasured(
          miniPlayerHeight: 0,
          navHeight: 0,
          stackGap: AppSpacing.floatingStackGap,
          safeBottom: 0,
        ),
        AppSpacing.md,
      );
    });
  });

  group('pageBottomPadding 按窗口宽度读取实测高度', () {
    /// 在指定窗口尺寸下调用一次 pageBottomPadding，返回算出的留白。
    ///
    /// 用 [floatingInsetsProvider] 注入「实测」高度（模拟壳层上报），
    /// 验证窄屏计入导航高度、宽屏忽略导航高度。
    Future<double> measure(
      WidgetTester tester, {
      required double width,
      double safeBottom = 0,
      double miniPlayerHeight = 62,
      double navHeight = 48,
      bool hasMiniPlayer = true,
    }) async {
      late double value;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            floatingInsetsProvider.overrideWith(
              () => _FixedFloatingInsetsNotifier(
                FloatingInsets(
                  miniPlayerHeight: miniPlayerHeight,
                  navHeight: navHeight,
                ),
              ),
            ),
            miniPlayerVisibleProvider.overrideWithValue(hasMiniPlayer),
          ],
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

    testWidgets('手机竖屏（compact）计入实测播放高度、导航高度与安全区', (tester) async {
      final mobile = await measure(tester, width: 390, safeBottom: 34);
      // 62 播放 + 48 导航 + 8 间距（只加一次） + 34 安全区 + 12 缓冲 = 164。
      expect(mobile, closeTo(164, 0.001));
    });

    testWidgets('桌面窗口（expanded）忽略导航高度，只留播放胶囊', (tester) async {
      final desktop = await measure(tester, width: 1280, navHeight: 48);
      // 62 播放 + 8 间距 + 12 缓冲，没有导航胶囊、没有安全区。
      expect(
        desktop,
        closeTo(62 + AppSpacing.floatingStackGap + AppSpacing.md, 0.001),
      );
    });

    testWidgets('同为一级页面，桌面留白比手机少', (tester) async {
      final mobile = await measure(tester, width: 390, safeBottom: 34);
      final desktop = await measure(tester, width: 1280);
      expect(desktop, lessThan(mobile));
    });

    testWidgets('无播放无导航时只留安全区 + 缓冲', (tester) async {
      final value = await measure(
        tester,
        width: 390,
        safeBottom: 34,
        miniPlayerHeight: 0,
        navHeight: 0,
        hasMiniPlayer: false,
      );
      expect(value, closeTo(34 + AppSpacing.md, 0.001));
    });
  });

  group('实测上报', () {
    testWidgets('FloatingHeightReporter 上报子组件实际高度，变化时同步更新', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      var height = 60.0;
      late StateSetter setState;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: StatefulBuilder(
              builder: (context, setStateFn) {
                setState = setStateFn;
                return Align(
                  alignment: Alignment.topLeft,
                  child: FloatingHeightReporter(
                    onHeightChanged: (h) {
                      container
                          .read(floatingInsetsProvider.notifier)
                          .setMiniPlayerHeight(h);
                    },
                    child: SizedBox(height: height, width: 100),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(container.read(floatingInsetsProvider).miniPlayerHeight, 60);

      setState(() => height = 84);
      await tester.pump();
      await tester.pump();
      expect(container.read(floatingInsetsProvider).miniPlayerHeight, 84);
    });

    test('FloatingInsetsNotifier 只在高度变化时更新状态', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(floatingInsetsProvider.notifier);
      notifier.setMiniPlayerHeight(70);
      expect(container.read(floatingInsetsProvider).miniPlayerHeight, 70);
      notifier.setMiniPlayerHeight(-5);
      expect(container.read(floatingInsetsProvider).miniPlayerHeight, 0);
      notifier.setNavHeight(48);
      expect(container.read(floatingInsetsProvider).navHeight, 48);
    });
  });
}

class _FixedFloatingInsetsNotifier extends FloatingInsetsNotifier {
  _FixedFloatingInsetsNotifier(this.initial);

  final FloatingInsets initial;

  @override
  FloatingInsets build() => initial;
}
