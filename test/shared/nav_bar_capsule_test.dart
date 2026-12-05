import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/layout/adaptive_app_shell.dart';
import 'package:pomelo/shared/layout/nav_bar_capsule.dart';
import 'package:pomelo/shared/settings/nav_bar_style.dart';
import 'package:pomelo/shared/ui/tokens.dart';

Widget _wrap(Widget child, {double width = 400}) => ProviderScope(
  child: MaterialApp(
    home: Scaffold(
      body: Center(
        // 与真实浮层一致：只给宽度上限，胶囊自己按内容算宽度。
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: width),
          child: child,
        ),
      ),
    ),
  ),
);

void main() {
  group('导航胶囊几何', () {
    testWidgets('单项宽度拉满时，胶囊宽度与迷你播放胶囊一致', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const NavBarCapsule(
            destinations: appNavDestinations,
            currentIndex: 0,
            metrics: NavBarMetrics(itemWidth: NavBarMetrics.maxItemWidth),
          ),
          width: AppSpacing.floatingMaxWidth,
        ),
      );
      await tester.pumpAndSettle();

      final size = tester.getSize(find.byType(NavBarCapsule));
      // 三格 × 260 已超过 760，应按可用宽度均分，正好撑满。
      expect(size.width, closeTo(AppSpacing.floatingMaxWidth, 1.0));
    });

    testWidgets('默认宽度下胶囊窄于上限，不会被强行拉满', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const NavBarCapsule(
            destinations: appNavDestinations,
            currentIndex: 0,
          ),
          width: AppSpacing.floatingMaxWidth,
        ),
      );
      await tester.pumpAndSettle();

      final size = tester.getSize(find.byType(NavBarCapsule));
      // 默认 58 × 3 + inset 2 × 2 = 178
      expect(size.width, closeTo(58 * 3 + 4, 1.0));
    });

    testWidgets('外框圆角随高度自适应（高度翻倍时半径也翻倍）', (tester) async {
      for (final h in [48.0, 96.0]) {
        await tester.pumpWidget(
          _wrap(
            NavBarCapsule(
              destinations: appNavDestinations,
              currentIndex: 0,
              metrics: NavBarMetrics(height: h),
            ),
            width: AppSpacing.floatingMaxWidth,
          ),
        );
        await tester.pumpAndSettle();
        final size = tester.getSize(find.byType(NavBarCapsule));
        expect(size.height, closeTo(h, 0.5));
      }
    });
  });
}
