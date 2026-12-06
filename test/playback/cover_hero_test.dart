import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/presentation/now_playing_bar.dart';

/// 迷你胶囊 → 播放页的封面 Hero 动画。
///
/// 验证「同一 tag 的两端能配对并产生飞行」——两端 tag 写岔时 Flutter
/// 不会报错，只是静默不做动画，真机上很容易漏看。
void main() {
  Future<void> pumpApp(WidgetTester tester, {required bool sameTag}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: GestureDetector(
                onTap: () => Navigator.of(context).push(
                  PageRouteBuilder<void>(
                    transitionDuration: const Duration(milliseconds: 300),
                    pageBuilder: (_, _, _) => const Scaffold(
                      body: Center(
                        child: SizedBox(
                          width: 300,
                          height: 300,
                          child: Hero(
                            tag: playerCoverHeroTag,
                            child: ColoredBox(color: Color(0xFF3678E2)),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                child: Hero(
                  tag: sameTag ? playerCoverHeroTag : 'other-tag',
                  child: const SizedBox(
                    width: 36,
                    height: 36,
                    child: ColoredBox(color: Color(0xFF3678E2)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(GestureDetector).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
  }

  /// 某个 Hero 内部那层 Offstage 当前是否处于「隐藏」状态（= 正在飞行）。
  bool flying(WidgetTester tester, Object tag) {
    final offstage = tester.widget<Offstage>(
      find
          .descendant(
            of: find.byWidgetPredicate((w) => w is Hero && w.tag == tag),
            matching: find.byType(Offstage),
          )
          .first,
    );
    return offstage.offstage;
  }

  testWidgets('同 tag：飞行中两端内容都被 Offstage，由 Overlay 里的 shuttle 显示', (
    tester,
  ) async {
    await pumpApp(tester, sameTag: true);

    // Hero 内部始终有一层 Offstage，只有飞行期间它的 offstage 才为 true。
    expect(flying(tester, playerCoverHeroTag), isTrue);

    await tester.pumpAndSettle();
    // 落位后终点尺寸生效。
    final endHero = tester.getSize(
      find.byWidgetPredicate(
        (w) =>
            w is Hero && w.tag == playerCoverHeroTag && w.child is ColoredBox,
      ),
    );
    expect(endHero.width, 300);
  });

  testWidgets('tag 不同则不发生飞行（对照组，证明上面的断言有区分力）', (tester) async {
    await pumpApp(tester, sameTag: false);

    expect(flying(tester, 'other-tag'), isFalse);

    await tester.pumpAndSettle();
  });
}
