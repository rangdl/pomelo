import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/app/scroll_behavior.dart';

/// 桌面端鼠标拖动手感：用于在电脑上复现移动端的滚动问题。
void main() {
  /// 桌面平台（windows）下跑，才能命中 [PomeloScrollBehavior] 的分支。
  Widget host(Widget child) => MaterialApp(
    scrollBehavior: const PomeloScrollBehavior(),
    theme: ThemeData(platform: TargetPlatform.windows),
    home: Scaffold(body: child),
  );

  Widget listOf(int count) => ListView.builder(
    itemCount: count,
    itemBuilder: (_, i) =>
        SizedBox(height: 100, child: Text('item $i', key: ValueKey('item-$i'))),
  );

  testWidgets('桌面端鼠标按住拖动可以滚动列表', (tester) async {
    await tester.pumpWidget(host(listOf(100)));
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    expect(position.pixels, 0);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(ListView)),
      kind: PointerDeviceKind.mouse,
    );
    // 向上拖 = 内容上移 = pixels 增大；分多步是为了越过 slop。
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      position.pixels,
      greaterThan(0),
      reason: '鼠标拖动后列表应当滚动（桌面端默认不支持鼠标拖动）',
    );
  });

  testWidgets('桌面端到底后还能继续下拉（有 overscroll 回弹）', (tester) async {
    await tester.pumpWidget(host(listOf(3)));
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    // 内容不足一屏：maxScrollExtent 为 0，直接处于底部。
    expect(position.maxScrollExtent, 0);

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(ListView)),
      kind: PointerDeviceKind.mouse,
    );
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump();
    }
    // 拖拽中位置越过 maxScrollExtent，说明允许 overscroll。
    expect(
      position.pixels,
      greaterThan(0),
      reason: 'ClampingScrollPhysics 下拖不动，BouncingScrollPhysics 才能拉出来',
    );
    await gesture.up();
    await tester.pumpAndSettle();
    // 松手回弹到边界。
    expect(position.pixels, 0);
  });

  testWidgets('鼠标拖动不会吞掉点击', (tester) async {
    var tapped = 0;
    await tester.pumpWidget(
      host(
        ListView(
          children: [
            SizedBox(
              height: 100,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => tapped++,
                child: const Text('tap me'),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.tap(find.text('tap me'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(tapped, 1);
  });
}
