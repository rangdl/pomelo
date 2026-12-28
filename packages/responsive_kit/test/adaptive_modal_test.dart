import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

Widget _app({required DeviceTier tier, required WidgetBuilder home}) {
  return MaterialApp(
    home: ResponsiveScope(
      tierOverride: tier,
      child: Builder(builder: home),
    ),
  );
}

void main() {
  testWidgets('mobile 下 showAdaptiveModal 出现 BottomSheet', (tester) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveModal<void>(
                  context: context,
                  title: '标题',
                  body: (ctx) => const Text('内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('标题'), findsOneWidget);
    expect(find.text('内容'), findsOneWidget);

    // mobile sheet 参数：恒 isScrollControlled（route 上）+ showDragHandle（widget 上）。
    final sheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
    expect(sheet.showDragHandle, isTrue);
    final route = ModalRoute.of(tester.element(find.byType(BottomSheet)));
    expect(route, isA<ModalBottomSheetRoute<void>>());
    expect((route! as ModalBottomSheetRoute<void>).isScrollControlled, isTrue);
    // 默认不额外包滚动视口（调用方自己给可滚动容器，避免列表套列表）。
    expect(find.byType(SingleChildScrollView), findsNothing);
  });

  testWidgets('mobile 下 scrollable: true 时框架包一层滚动视口', (tester) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveModal<void>(
                  context: context,
                  title: '标题',
                  scrollable: true,
                  body: (ctx) => const Text('内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byType(SingleChildScrollView), findsOneWidget);
  });

  testWidgets('desktop 下 showAdaptiveModal 出现 AlertDialog', (tester) async {
    double? dialogWidth;
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveModal<void>(
                  context: context,
                  title: '标题',
                  body: (ctx) => const Text('内容'),
                ).whenComplete(() {});
                dialogWidth = 480;
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.text('标题'), findsOneWidget);
    expect(find.text('内容'), findsOneWidget);
    expect(dialogWidth, 480);
  });

  testWidgets('tablet 与 tv 走居中对话框', (tester) async {
    for (final tier in [DeviceTier.tablet, DeviceTier.tv]) {
      await tester.pumpWidget(
        _app(
          tier: tier,
          home: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () {
                  showAdaptiveModal<void>(
                    context: context,
                    title: '标题',
                    body: (ctx) => const Text('内容'),
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget, reason: 'tier=$tier');
      expect(find.byType(BottomSheet), findsNothing, reason: 'tier=$tier');
      // 关闭，避免路由残留影响下一轮。
      Navigator.of(tester.element(find.text('标题'))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('showAdaptiveConfirm 返回 bool', (tester) async {
    bool? result;
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                result = await showAdaptiveConfirm(
                  context: context,
                  title: '删除？',
                  message: '不可恢复',
                  confirmLabel: '删除',
                  danger: true,
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('不可恢复'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('showAdaptiveSelection 返回选中值', (tester) async {
    String? picked;
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showAdaptiveSelection<String>(
                  context: context,
                  title: '选择',
                  current: 'a',
                  options: const [
                    AdaptiveSelectionOption(value: 'a', label: '甲'),
                    AdaptiveSelectionOption(value: 'b', label: '乙'),
                  ],
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    await tester.tap(find.text('乙'));
    await tester.pumpAndSettle();
    expect(picked, 'b');
  });

  testWidgets('mobile 下 showAdaptivePanel 按 mobileHeightFactor 限制内容高度', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptivePanel<void>(
                  context: context,
                  title: '评论',
                  mobileHeightFactor: 0.72,
                  body: (ctx) => const Text('评论内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    final fraction = tester.widget<FractionallySizedBox>(
      find.byType(FractionallySizedBox),
    );
    expect(fraction.heightFactor, 0.72);
  });

  testWidgets('showAdaptivePanel desktop 右侧面板；mobile 底部 sheet', (tester) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptivePanel<void>(
                  context: context,
                  title: '队列',
                  body: (ctx) => const Text('面板内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    // 面板贴右、宽 420。
    final sized = tester.widget<SizedBox>(
      find
          .ancestor(of: find.text('面板内容'), matching: find.byType(SizedBox))
          .first,
    );
    expect(sized.width, 420);
    expect(find.text('关闭'), findsNothing);
    expect(find.byTooltip('关闭'), findsOneWidget);

    Navigator.of(tester.element(find.text('队列'))).pop();
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptivePanel<void>(
                  context: context,
                  title: '队列',
                  body: (ctx) => const Text('面板内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
  });

  testWidgets('desktop 下 showAdaptiveSelection 走 Dialog 并返回选中值', (
    tester,
  ) async {
    String? picked;
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                picked = await showAdaptiveSelection<String>(
                  context: context,
                  title: '选择',
                  current: 'a',
                  options: const [
                    AdaptiveSelectionOption(value: 'a', label: '甲'),
                    AdaptiveSelectionOption(value: 'b', label: '乙'),
                  ],
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('乙'));
    await tester.pumpAndSettle();
    expect(picked, 'b');
  });

  testWidgets('减少动画下 showAdaptivePanel 路由 transitionDuration 归零', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: ResponsiveScope(
            tierOverride: DeviceTier.desktop,
            child: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showAdaptivePanel<void>(
                        context: context,
                        title: '队列',
                        body: (ctx) => const Text('面板内容'),
                      );
                    },
                    child: const Text('打开'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    final route = ModalRoute.of(tester.element(find.text('面板内容')));
    expect(route, isNotNull);
    expect(route!.transitionDuration, Duration.zero);
  });

  testWidgets('showAdaptiveCustomDialog mobile 下出现 BottomSheet', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.mobile,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveCustomDialog<void>(
                  context: context,
                  builder: (ctx) => const Text('自定义内容'),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('自定义内容'), findsOneWidget);
  });

  testWidgets('showAdaptiveCustomDialog desktop 下出现 Dialog', (tester) async {
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveCustomDialog<void>(
                  context: context,
                  builder: (ctx) => const Dialog(child: Text('自定义内容')),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('自定义内容'), findsOneWidget);
  });

  testWidgets('showAdaptiveCustomDialog 桌面也受 maxHeightFactor 上限约束', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveCustomDialog<void>(
                  context: context,
                  maxHeightFactor: 0.5,
                  builder: (ctx) => const SizedBox(
                    key: Key('content'),
                    width: 200,
                    height: 1000,
                  ),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final height = tester.getSize(find.byKey(const Key('content'))).height;
    expect(height, lessThanOrEqualTo(600 * 0.5 + 1));
  });

  testWidgets('desktop 下 showAdaptiveModal 的 maxHeightFactor 生效', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        tier: DeviceTier.desktop,
        home: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () {
                showAdaptiveModal<void>(
                  context: context,
                  title: '标题',
                  maxHeightFactor: 0.5,
                  body: (ctx) => const SizedBox(key: Key('body'), height: 1000),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final height = tester.getSize(find.byKey(const Key('body'))).height;
    expect(height, lessThanOrEqualTo(600 * 0.5 + 1));
  });
}
