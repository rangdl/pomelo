import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/ui/motion.dart';
import 'package:pomelo/shared/ui/tokens.dart';
import 'package:pomelo/shared/widgets/adaptive_dialog.dart';

/// 响应式几何契约（docs/ui-constraints-optimization-plan.md §3.6）。
///
/// 用真实窗口尺寸模拟四类典型设备（含手机横屏单侧挖孔），断言：
/// - 高度降级（915×412 → `xs`）；
/// - 镜像安全区（左右 padding 相等）；
/// - `ContentFrame` 限宽（sm 720 / md·lg 960）；
/// - `showAppPanel` 桌面贴右宽 420、移动端底部 sheet；
/// - 减少动画下动效令牌归零。
void main() {
  /// 以给定逻辑窗口尺寸与安全区搭建带镜像安全区 + 响应式作用域的测试环境。
  ///
  /// 测试进程里 `FLUTTER_TEST` 让默认平台恒为 Android：要桌面分级时传
  /// [tierOverride]，`band` 始终按真实窗口尺寸由 `resolveBand` 计算。
  Future<void> pumpAt(
    WidgetTester tester, {
    required Size size,
    EdgeInsets padding = EdgeInsets.zero,
    DeviceTier? tierOverride,
    required WidgetBuilder home,
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    tester.view.padding = FakeViewPadding(
      left: padding.left,
      top: padding.top,
      right: padding.right,
      bottom: padding.bottom,
    );
    tester.view.viewPadding = FakeViewPadding(
      left: padding.left,
      top: padding.top,
      right: padding.right,
      bottom: padding.bottom,
    );
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MirroredSideInsets(
          child: AppResponsiveScope(
            tierOverride: tierOverride,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
        home: Builder(builder: home),
      ),
    );
  }

  group('窗口几何与渲染', () {
    testWidgets('915×412 手机横屏（左 36 挖孔）：高度降级 xs、tier mobile、左右 padding 镜像相等', (
      tester,
    ) async {
      late WidthBand band;
      late DeviceTier tier;
      late EdgeInsets padding;
      await pumpAt(
        tester,
        size: const Size(915, 412),
        padding: const EdgeInsets.only(left: 36, top: 8, bottom: 12),
        home: (context) {
          band = context.band;
          tier = context.tier;
          padding = MediaQuery.paddingOf(context);
          return const SizedBox.expand();
        },
      );
      expect(band, WidthBand.xs);
      expect(tier, DeviceTier.mobile);
      expect(padding.left, 36);
      expect(padding.right, 36);
      expect(padding.top, 8);
      expect(padding.bottom, 12);
      // 局部尺寸落档同样考虑高度。
      expect(
        tester
            .element(find.byType(SizedBox).first)
            .bandForSize(const Size(915, 412)),
        WidthBand.xs,
      );
    });

    testWidgets('915×412 手机横屏（左 48 右 36 挖孔）：左右 padding 均取 48', (tester) async {
      late EdgeInsets padding;
      await pumpAt(
        tester,
        size: const Size(915, 412),
        padding: const EdgeInsets.only(left: 48, right: 36),
        home: (context) {
          padding = MediaQuery.paddingOf(context);
          return const SizedBox.expand();
        },
      );
      expect(padding.left, 48);
      expect(padding.right, 48);
    });

    testWidgets('768×1024 平板：sm 档、tier tablet、ContentFrame 限宽 720', (
      tester,
    ) async {
      late WidthBand band;
      late DeviceTier tier;
      await pumpAt(
        tester,
        size: const Size(768, 1024),
        home: (context) {
          band = context.band;
          tier = context.tier;
          return Scaffold(
            body: Center(
              child: ContentFrame(
                child: SizedBox(key: const Key('frame'), height: 40),
              ),
            ),
          );
        },
      );
      expect(band, WidthBand.sm);
      expect(tier, DeviceTier.tablet);
      expect(tester.getSize(find.byKey(const Key('frame'))).width, 720);
    });

    testWidgets('1280×800 桌面：lg 档、tier desktop、ContentFrame 限宽 960', (
      tester,
    ) async {
      late WidthBand band;
      late DeviceTier tier;
      await pumpAt(
        tester,
        size: const Size(1280, 800),
        tierOverride: DeviceTier.desktop,
        home: (context) {
          band = context.band;
          tier = context.tier;
          return Scaffold(
            body: Center(
              child: ContentFrame(
                child: SizedBox(key: const Key('frame'), height: 40),
              ),
            ),
          );
        },
      );
      expect(band, WidthBand.lg);
      expect(tier, DeviceTier.desktop);
      expect(tester.getSize(find.byKey(const Key('frame'))).width, 960);
    });

    testWidgets('1000×700 平板：md 档，ContentFrame 限宽 960', (tester) async {
      late WidthBand band;
      await pumpAt(
        tester,
        size: const Size(1000, 700),
        home: (context) {
          band = context.band;
          return Scaffold(
            body: Center(
              child: ContentFrame(
                child: SizedBox(key: const Key('frame'), height: 40),
              ),
            ),
          );
        },
      );
      expect(band, WidthBand.md);
      expect(tester.getSize(find.byKey(const Key('frame'))).width, 960);
    });
  });

  group('showAppPanel 按 DeviceTier 分流', () {
    testWidgets('桌面：右侧面板宽 420、贴右、铺满高度', (tester) async {
      await pumpAt(
        tester,
        size: const Size(1280, 800),
        tierOverride: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAppPanel<void>(
                  context: context,
                  title: '队列',
                  body: (_) => const Text('面板内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(BottomSheet), findsNothing);
      final panel = find
          .ancestor(of: find.text('面板内容'), matching: find.byType(SizedBox))
          .first;
      expect(tester.widget<SizedBox>(panel).width, AppLayout.panelWidthDesktop);
      final rect = tester.getRect(panel);
      expect(rect.right, 1280);
      expect(rect.height, 800);
    });

    testWidgets('移动端：同一调用出底部 sheet，并按比例限制内容高度', (tester) async {
      await pumpAt(
        tester,
        size: const Size(915, 412),
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAppPanel<void>(
                  context: context,
                  title: '评论',
                  mobileHeightFactor: AppLayout.mobileListSheetHeightFactor,
                  body: (_) => const Text('评论内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      final fraction = tester.widget<FractionallySizedBox>(
        find.byType(FractionallySizedBox),
      );
      expect(fraction.heightFactor, AppLayout.mobileListSheetHeightFactor);
    });
  });

  testWidgets('系统开启减少动画：AppMotion.of 时长归零', (tester) async {
    late Duration duration;
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(1280, 800),
            disableAnimations: true,
          ),
          child: Builder(
            builder: (context) {
              duration = AppMotion.of(context, AppMotion.standard);
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    expect(duration, Duration.zero);
  });
}
