import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 歌词区「不可滚动时应把手势让给外层下拉关闭」的回归。
///
/// 之前歌词区的 ListView 会吞掉竖向拖拽：外层 GestureDetector 收不到手势，
/// 在歌词区下滑关不掉播放页。这里用一个与实现同构的最小结构验证
/// NeverScrollableScrollPhysics 确实会让手势穿透。
void main() {
  /// 外层：下拉超过阈值就记为「关闭」。
  /// 内层：一个列表，物理由 [scrollable] 决定。
  Widget build({required bool scrollable, required VoidCallback onClose}) {
    return MaterialApp(
      home: GestureDetector(
        onVerticalDragEnd: (d) {
          if ((d.primaryVelocity ?? 0) > 700 ||
              (d.velocity.pixelsPerSecond.dy) > 700) {
            onClose();
          }
        },
        child: ListView.builder(
          physics: scrollable
              ? const ClampingScrollPhysics()
              : const NeverScrollableScrollPhysics(),
          itemCount: 40,
          itemBuilder: (_, i) =>
              SizedBox(height: 40, child: Center(child: Text('第 $i 行歌词'))),
        ),
      ),
    );
  }

  testWidgets('不可滚动时下滑手势穿透到外层，触发关闭', (tester) async {
    var closed = false;
    await tester.pumpWidget(
      build(scrollable: false, onClose: () => closed = true),
    );

    await tester.fling(find.text('第 0 行歌词'), const Offset(0, 400), 1200);
    await tester.pumpAndSettle();

    expect(closed, isTrue, reason: '歌词不可滚动时，下滑应能关闭页面');
  });

  testWidgets('可滚动时下滑手势被列表消费，不触发关闭（防止误关）', (tester) async {
    var closed = false;
    await tester.pumpWidget(
      build(scrollable: true, onClose: () => closed = true),
    );

    // 先滚到中间，确保向下拖拽是在「非顶部」位置。
    final list = find.byType(Scrollable);
    await tester.drag(list, const Offset(0, -600));
    await tester.pumpAndSettle();

    await tester.fling(list, const Offset(0, 400), 1200);
    await tester.pumpAndSettle();

    expect(closed, isFalse, reason: '歌词可滚动时，下滑应滚歌词而不是关页面');
  });
}
