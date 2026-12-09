import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 播放页下滑关闭手势的回归：「拖住之后往回收，页面必须跟着回去」。
///
/// 之前只在 `delta.dy > 0` 时累加位移，手指往回走位移却不变，页面卡在
/// 半路——松手前只能干看着，体验上就是「拖下去就拉不回来了」。
/// 这里用与 `_PlayerSheetBody` 同构的最小结构复刻那段手势逻辑。
void main() {
  /// 与 player_sheet.dart 相同的位移累加规则。
  Widget build({
    required ValueNotifier<double> dragDy,
    required VoidCallback onClose,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: GestureDetector(
          onVerticalDragUpdate: (d) {
            dragDy.value = (dragDy.value + d.delta.dy).clamp(
              0.0,
              double.infinity,
            );
          },
          onVerticalDragEnd: (d) {
            if (dragDy.value > 120 || (d.primaryVelocity ?? 0) > 700) {
              onClose();
            } else {
              dragDy.value = 0;
            }
          },
          // GestureDetector 默认只在有子绘制内容处命中；SizedBox 无绘制层，
          // 事件打不中，这里用整块铺满的 ColoredBox 提供命中的区域。
          child: const ColoredBox(
            color: Colors.black,
            child: SizedBox.expand(),
          ),
        ),
      ),
    );
  }

  testWidgets('向下拖再向上拖回原位，松手不关闭', (tester) async {
    final dragDy = ValueNotifier<double>(0);
    var closed = false;
    await tester.pumpWidget(
      build(dragDy: dragDy, onClose: () => closed = true),
    );

    final gesture = await tester.startGesture(const Offset(200, 300));
    addTearDown(gesture.removePointer);
    await tester.pump(const Duration(milliseconds: 16));

    // 往下拖 200：超过阈值。
    await gesture.moveBy(const Offset(0, 200));
    await tester.pump(const Duration(milliseconds: 16));
    expect(dragDy.value, closeTo(200, 0.001));

    // 往回拖 180：位移必须跟着减小，而不是纹丝不动。
    await gesture.moveBy(const Offset(0, -180));
    await tester.pump(const Duration(milliseconds: 16));
    expect(dragDy.value, closeTo(20, 0.001), reason: '向上拖拽应把页面推回去');

    // 此时位移已低于阈值，松手应回弹而不是关闭。
    await gesture.up();
    await tester.pumpAndSettle();
    expect(closed, isFalse, reason: '拖回阈值内松手不应关闭播放页');
    expect(dragDy.value, 0);
  });

  testWidgets('拖到原位上，位移被夹在 0，不会露出顶部以外的黑边', (tester) async {
    final dragDy = ValueNotifier<double>(0);
    await tester.pumpWidget(build(dragDy: dragDy, onClose: () {}));

    final gesture = await tester.startGesture(const Offset(200, 300));
    addTearDown(gesture.removePointer);
    await tester.pump(const Duration(milliseconds: 16));

    await gesture.moveBy(const Offset(0, 80));
    await tester.pump(const Duration(milliseconds: 16));
    expect(dragDy.value, closeTo(80, 0.001));

    // 往上拖得比已经拖下去的还多：屏幕内容不能跑到顶部以上。
    await gesture.moveBy(const Offset(0, -160));
    await tester.pump(const Duration(milliseconds: 16));

    expect(dragDy.value, 0, reason: '位移下限是 0');
    await gesture.up();
    await tester.pumpAndSettle();
  });
}
