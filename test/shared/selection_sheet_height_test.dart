import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/ui/tokens.dart';
import 'package:pomelo/shared/widgets/widgets.dart';

/// 选项弹层封顶回归：长列表不撑满整屏，短列表仍按内容高度收缩。
void main() {
  Future<void> pumpAndOpen(
    WidgetTester tester, {
    required int optionCount,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AppResponsiveScope(
          tierOverride: DeviceTier.mobile,
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => showSelectionSheet<int>(
                  context: context,
                  title: '选项',
                  options: [
                    for (var i = 0; i < optionCount; i++)
                      SelectionOption(value: i, label: '选项 $i'),
                  ],
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('长选项列表高度封顶（≤ 72% 屏高）且可滚动', (tester) async {
    await pumpAndOpen(tester, optionCount: 30);

    expect(find.byType(BottomSheet), findsOneWidget);
    final scroll = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroll, findsOneWidget);
    final height = tester.getSize(scroll).height;
    expect(
      height,
      lessThanOrEqualTo(844 * AppLayout.mobileListSheetHeightFactor + 1),
      reason: '选项弹层不应撑满整屏',
    );
    expect(height, greaterThan(100));
    expect(tester.takeException(), isNull);
  });

  testWidgets('短选项列表按内容高度收缩，不留大片空白', (tester) async {
    await pumpAndOpen(tester, optionCount: 2);

    final scroll = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(SingleChildScrollView),
    );
    final height = tester.getSize(scroll).height;
    expect(height, lessThan(300), reason: '短列表应按内容高度收缩，而不是固定 72%');
    expect(tester.takeException(), isNull);
  });
}
