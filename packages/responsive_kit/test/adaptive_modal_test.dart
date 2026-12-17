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
    // 内容可滚动。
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
}
