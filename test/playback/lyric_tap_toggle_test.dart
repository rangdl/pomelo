import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// 歌词区点击切换的回归。
///
/// 两个约束同时成立才算对：
/// 1. 点歌词区（包括点在某一行文字上）能触发切换；
/// 2. 歌词可滚动时，拖拽仍然滚歌词，不会因为外层 onTap 被误判。
void main() {
  /// 与播放页同构：外层 GestureDetector(onTap) 包一个列表，物理由
  /// [scrollable] 决定。
  Widget build({required bool scrollable, required VoidCallback onToggle}) {
    return MaterialApp(
      home: Scaffold(
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onToggle,
          child: ListView.builder(
            physics: scrollable
                ? const ClampingScrollPhysics()
                : const NeverScrollableScrollPhysics(),
            itemCount: 40,
            itemBuilder: (_, i) => SizedBox(
              height: 40,
              // 行内不再有 InkWell，文字本身不拦截手势。
              child: Center(child: Text('第 $i 行歌词')),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('点在某一行歌词文字上也能触发切换', (tester) async {
    var toggled = false;
    await tester.pumpWidget(
      build(scrollable: false, onToggle: () => toggled = true),
    );

    await tester.tap(find.text('第 0 行歌词'));
    await tester.pumpAndSettle();

    expect(toggled, isTrue);
  });

  testWidgets('点空白区域同样触发切换', (tester) async {
    var toggled = false;
    await tester.pumpWidget(
      build(scrollable: false, onToggle: () => toggled = true),
    );

    // 列表底部以外的空白（父级 GestureDetector 的区域）。
    await tester.tapAt(const Offset(400, 590));
    await tester.pumpAndSettle();

    expect(toggled, isTrue);
  });

  testWidgets('可滚动时拖拽只滚歌词，不触发切换', (tester) async {
    var toggled = false;
    await tester.pumpWidget(
      build(scrollable: true, onToggle: () => toggled = true),
    );

    await tester.drag(find.byType(Scrollable), const Offset(0, -200));
    await tester.pumpAndSettle();

    expect(toggled, isFalse, reason: '拖拽滚动不应被当成点击');
  });
}
