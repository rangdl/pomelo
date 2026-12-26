import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/widgets/widgets.dart';

/// StepperSettingItem 行为回归：步进、边界禁用、长按连续、数值展示。
void main() {
  Future<void> pump(
    WidgetTester tester, {
    required double initial,
    required ValueChanged<double> onChanged,
    double min = 0,
    double max = 100,
    double step = 5,
  }) async {
    var value = initial;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => StepperSettingItem(
              icon: Icons.volume_up_rounded,
              title: '音量',
              value: value,
              min: min,
              max: max,
              step: step,
              labelOf: (v) => '${v.round()}%',
              onChanged: (v) {
                onChanged(v);
                setState(() => value = v);
              },
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('点加号/减号各步进一档，中间显示当前值', (tester) async {
    final values = <double>[];
    await pump(tester, initial: 50, onChanged: values.add);

    expect(find.text('50%'), findsOneWidget);

    await tester.tap(find.byTooltip('音量增大'));
    await tester.pumpAndSettle();
    expect(values, [55]);
    expect(find.text('55%'), findsOneWidget);

    await tester.tap(find.byTooltip('音量减小'));
    await tester.pumpAndSettle();
    expect(values, [55, 50]);
    expect(find.text('50%'), findsOneWidget);
  });

  testWidgets('到达边界时对应按钮禁用', (tester) async {
    final values = <double>[];
    await pump(tester, initial: 0, onChanged: values.add);

    final minus = tester.widget<IconButton>(
      find
          .ancestor(
            of: find.byTooltip('音量减小'),
            matching: find.byType(IconButton),
          )
          .first,
    );
    // 0 已在下限：减号禁用，加号可用。
    expect(minus.onPressed, isNull);
    expect(
      tester
          .widget<IconButton>(
            find
                .ancestor(
                  of: find.byTooltip('音量增大'),
                  matching: find.byType(IconButton),
                )
                .first,
          )
          .onPressed,
      isNotNull,
    );
    expect(values, isEmpty);
  });

  testWidgets('长按连续调整，松手后不再补一档', (tester) async {
    final values = <double>[];
    await pump(tester, initial: 0, onChanged: values.add);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byTooltip('音量增大')),
    );
    // 超过 400ms 长按延迟后开始连续步进。
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(values.length, greaterThanOrEqualTo(2), reason: '长按应连续步进多档');
    final afterRelease = values.length;
    await tester.pump(const Duration(milliseconds: 300));
    expect(values.length, afterRelease, reason: '松手后不应继续步进，也不应补一档');
    expect(values, orderedEquals([for (final v in values) v]));
  });

  testWidgets('长按到上限后停止空转，下一次点另一侧第一下不会被吞', (tester) async {
    final values = <double>[];
    await pump(tester, initial: 90, onChanged: values.add);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byTooltip('音量增大')),
    );
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(values.last, 100);
    final countAtRelease = values.length;
    await tester.pump(const Duration(milliseconds: 300));
    expect(values.length, countAtRelease, reason: '到上限后定时器应停止');

    await tester.tap(find.byTooltip('音量减小'));
    await tester.pumpAndSettle();
    expect(values.last, 95, reason: '下一次点另一侧第一下必须生效');
  });

  testWidgets('速度范围 0.1–5.0 时 3.0x 显示正确且可继续步进', (tester) async {
    final values = <double>[];
    var value = 3.0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => StepperSettingItem(
              icon: Icons.speed_rounded,
              title: '播放速度',
              value: value,
              min: 0.1,
              max: 5.0,
              step: 0.05,
              labelOf: (v) => '${v.toStringAsFixed(2)}x',
              onChanged: (v) {
                values.add(v);
                setState(() => value = v);
              },
            ),
          ),
        ),
      ),
    );
    expect(find.text('3.00x'), findsOneWidget);
    await tester.tap(find.byTooltip('播放速度增大'));
    await tester.pumpAndSettle();
    expect(values.single, closeTo(3.05, 1e-9));
    expect(find.text('3.05x'), findsOneWidget);
  });

  testWidgets('速度 0.05 步进不会出现浮点脏值', (tester) async {
    final values = <double>[];
    var value = 1.0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => StepperSettingItem(
              icon: Icons.speed_rounded,
              title: '播放速度',
              value: value,
              min: 0.1,
              max: 5.0,
              step: 0.05,
              labelOf: (v) => '${v.toStringAsFixed(2)}x',
              onChanged: (v) {
                values.add(v);
                setState(() => value = v);
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('播放速度增大'));
    await tester.pumpAndSettle();
    expect(values.single, 1.05);
    expect(find.text('1.05x'), findsOneWidget);
  });
}
