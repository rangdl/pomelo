import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/ui/motion.dart';

/// 动效令牌与系统「减少动画」降级的契约。
void main() {
  group('AppMotion', () {
    test('令牌取值符合规范', () {
      expect(AppMotion.press, const Duration(milliseconds: 90));
      expect(AppMotion.quick, const Duration(milliseconds: 160));
      expect(AppMotion.standard, const Duration(milliseconds: 240));
      expect(AppMotion.emphasized, const Duration(milliseconds: 320));
      expect(AppMotion.sheetIn, const Duration(milliseconds: 320));
      expect(AppMotion.sheetOut, const Duration(milliseconds: 220));
    });

    testWidgets('系统未开启减少动画时原样返回时长', (tester) async {
      late Duration resolved;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              resolved = AppMotion.of(context, AppMotion.standard);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(AppMotion.reduced(tester.element(find.byType(SizedBox))), isFalse);
      expect(resolved, AppMotion.standard);
    });

    testWidgets('系统开启减少动画时时长归零', (tester) async {
      late Duration resolved;
      late bool reduced;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Builder(
              builder: (context) {
                reduced = AppMotion.reduced(context);
                resolved = AppMotion.of(context, AppMotion.emphasized);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      expect(reduced, isTrue);
      expect(resolved, Duration.zero);
    });

    testWidgets('减少动画下隐式动画一帧内到达终态', (tester) async {
      var visible = false;
      late StateSetter setState;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: StatefulBuilder(
              builder: (context, setter) {
                setState = setter;
                return AnimatedOpacity(
                  opacity: visible ? 1 : 0,
                  duration: AppMotion.of(context, AppMotion.quick),
                  child: const SizedBox(width: 10, height: 10),
                );
              },
            ),
          ),
        ),
      );
      setState(() => visible = true);
      await tester.pump();
      final fade = tester.widget<FadeTransition>(
        find.byType(FadeTransition).first,
      );
      expect(fade.opacity.value, 1);
    });
  });
}
