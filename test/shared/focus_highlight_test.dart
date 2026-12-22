import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/widgets/focus_highlight.dart';

void main() {
  testWidgets('后代获得焦点时显示焦点环', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppFocusHighlight(
            child: ElevatedButton(
              autofocus: true,
              onPressed: () {},
              child: const Text('按钮'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<State>(find.byType(AppFocusHighlight));
    expect(state.mounted, isTrue);
    // 焦点环通过 DecoratedBox 描边绘制：确认存在 primary 色描边。
    final decorated = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(AppFocusHighlight),
            matching: find.byType(DecoratedBox),
          ),
        )
        .where((box) {
          final d = box.decoration;
          return d is BoxDecoration && d.border != null;
        });
    expect(decorated, isNotEmpty);
  });

  testWidgets('无焦点时不绘制描边', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppFocusHighlight(
            child: ElevatedButton(onPressed: () {}, child: const Text('按钮')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final decorated = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(AppFocusHighlight),
            matching: find.byType(DecoratedBox),
          ),
        )
        .where((box) {
          final d = box.decoration;
          return d is BoxDecoration && d.border != null;
        });
    expect(decorated, isEmpty);
  });
}
