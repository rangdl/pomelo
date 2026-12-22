import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:responsive_kit/responsive_kit.dart';

void main() {
  testWidgets('ContentFrame 显式 maxWidth 居中限宽', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContentFrame(
            maxWidth: 300,
            child: Container(key: const Key('child'), height: 10),
          ),
        ),
      ),
    );
    final box = tester.getSize(find.byKey(const Key('child')));
    expect(box.width, 300);
    final center = tester.getCenter(find.byKey(const Key('child')));
    final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
    expect(center.dx, closeTo(screen.width / 2, 0.01));
  });

  testWidgets('ContentFrame 无 maxWidth 时按 band 取配置', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ResponsiveScope(
          bandOverride: WidthBand.sm,
          child: const Scaffold(
            body: ContentFrame(child: SizedBox(key: Key('child'), height: 10)),
          ),
        ),
      ),
    );
    expect(tester.getSize(find.byKey(const Key('child'))).width, 720);
  });

  testWidgets('FocusHighlight 聚焦时绘制 primary 描边并响应 Enter', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        ),
        home: Scaffold(
          body: Center(
            child: FocusHighlight(
              autofocus: true,
              onTap: () => taps++,
              child: const SizedBox(width: 50, height: 50),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final decorated = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byType(FocusHighlight),
        matching: find.byType(DecoratedBox),
      ),
    );
    final decoration = decorated.decoration as BoxDecoration;
    expect(decoration.border, isNotNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(taps, 1);
  });

  testWidgets('FocusHighlight 未聚焦无描边', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FocusHighlight(child: const SizedBox(width: 50, height: 50)),
        ),
      ),
    );
    final decorated = tester.widget<DecoratedBox>(
      find.descendant(
        of: find.byType(FocusHighlight),
        matching: find.byType(DecoratedBox),
      ),
    );
    expect((decorated.decoration as BoxDecoration).border, isNull);
  });
}
