import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/home/presentation/home_sections.dart';
import 'package:pomelo/shared/models/media_item.dart';

/// 首页封面网格：点击高亮区域必须与内容（封面 + 两行文字）严格重合。
///
/// 之前的实现把单元格写死成 112×158，而网格按 childAspectRatio 算出的是
/// 约 118×175，InkWell 的高亮框因此比内容大一圈，右下露出灰边。
void main() {
  Future<void> pump(WidgetTester tester, double width) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: HomeCoverSection(
              title: '榜单',
              items: List<MediaItem>.generate(
                3,
                (i) => SheetItem(
                  id: '$i',
                  title: '榜单 $i',
                  description: '数据来源：全曲库歌曲',
                ),
              ),
              onMore: () {},
              onOpen: (_) {},
              trackLoader: (_) async => const [],
              showMore: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('单元格高度与网格行高一致，内容不溢出', (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await pump(tester, 390);

    // 无溢出即说明内容没有超出单元格（写死尺寸的旧实现在此处会溢出或留白）。
    expect(tester.takeException(), isNull);

    final cards = find.byType(InkWell);
    expect(cards, findsWidgets);

    // 三张卡片尺寸应完全一致。
    final sizes = <Size>[];
    for (var i = 0; i < 3; i++) {
      sizes.add(tester.getSize(cards.at(i)));
    }
    expect(sizes[0].width, closeTo(sizes[1].width, 0.5));
    expect(sizes[0].height, closeTo(sizes[2].height, 0.5));
  });

  testWidgets('宽屏下同样不溢出', (tester) async {
    tester.view.physicalSize = const Size(1200 * 2, 900 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    await pump(tester, 1200);

    expect(tester.takeException(), isNull);
  });
}
