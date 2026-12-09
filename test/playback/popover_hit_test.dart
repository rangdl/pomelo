import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/presentation/player_popovers.dart';

/// 浮层能否被点击的回归。
///
/// 曾经浮层挂在 Navigator 的 OverlayEntry 上，因播放页路由 `maintainState`
/// 触发 `debugNeedsLayout` 断言，改成页面内 Stack 子节点后又出了新问题：
/// 外层 Stack 是 `StackFit.loose`，非 positioned 子节点只按内容大小撑开，
/// 浮层那一层拿不到整屏约束，遮罩与面板的命中区域全部错位——滑块拖不动、
/// 按钮点不了。
///
/// 这里搭一个与 DesktopPlayerLayout 同构的最小结构（按钮 + LayerLink +
/// 整屏 Stack + 浮层），验证点击确实能落到面板上。
void main() {
  /// 构造成：铺满的 Stack，底部一个触发按钮，点开后在其上方浮出面板。
  Widget build({
    required bool open,
    required LayerLink link,
    required VoidCallback onDismiss,
    required Widget child,
    required VoidCallback onTrigger,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Stack(
          // 与实现一致：必须 expand，否则浮层拿不到整屏约束。
          fit: StackFit.expand,
          children: [
            Align(
              alignment: Alignment.bottomCenter,
              child: CompositedTransformTarget(
                link: link,
                child: TextButton(
                  onPressed: onTrigger,
                  child: const Text('打开'),
                ),
              ),
            ),
            if (open)
              PopoverLayer(link: link, onDismiss: onDismiss, child: child),
          ],
        ),
      ),
    );
  }

  testWidgets('浮层打开后，面板上的按钮能点到', (tester) async {
    final link = LayerLink();
    var open = false;
    var dismissed = false;
    var tapped = false;

    late StateSetter setState;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setter) {
          setState = setter;
          return build(
            open: open,
            link: link,
            onDismiss: () => setState(() => dismissed = true),
            onTrigger: () => setState(() => open = true),
            child: SizedBox(
              width: 200,
              height: 160,
              child: ColoredBox(
                color: const Color(0xFF222222),
                child: Center(
                  child: TextButton(
                    onPressed: () => tapped = true,
                    child: const Text('面板按钮'),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    expect(find.text('面板按钮'), findsOneWidget);

    await tester.tap(find.text('面板按钮'));
    await tester.pumpAndSettle();

    expect(tapped, isTrue, reason: '面板内的按钮必须能点到');
    expect(dismissed, isFalse, reason: '点面板内部不应关闭浮层');
  });

  testWidgets('浮层打开后，面板内滑块能拖动', (tester) async {
    final link = LayerLink();
    double? reported;

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          return build(
            open: true,
            link: link,
            onDismiss: () {},
            onTrigger: () {},
            child: SizedBox(
              width: 200,
              height: 160,
              child: ColoredBox(
                color: const Color(0xFF222222),
                child: Slider(
                  value: 50,
                  max: 100,
                  onChanged: (_) {},
                  onChangeEnd: (v) => reported = v,
                ),
              ),
            ),
          );
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.drag(find.byType(Slider), const Offset(40, 0));
    await tester.pumpAndSettle();

    expect(reported, isNotNull, reason: '滑块必须能拖动并回调');
  });

  testWidgets('点面板外部关闭浮层', (tester) async {
    final link = LayerLink();
    var dismissed = false;

    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) {
          return build(
            open: true,
            link: link,
            onDismiss: () => dismissed = true,
            onTrigger: () {},
            child: const SizedBox(
              width: 120,
              height: 80,
              child: ColoredBox(color: Color(0xFF222222)),
            ),
          );
        },
      ),
    );
    await tester.pumpAndSettle();

    // 点顶部空白处（面板在底部按钮上方，顶部必然在面板外）。
    await tester.tapAt(const Offset(400, 40));
    await tester.pumpAndSettle();

    expect(dismissed, isTrue, reason: '点面板外应关闭浮层');
  });
}
