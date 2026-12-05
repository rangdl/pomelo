import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/home/presentation/home_sections.dart';
import 'package:pomelo/shared/models/media_item.dart';
import 'package:pomelo/shared/models/track.dart';

/// 首页「单条目 → 平铺歌曲」的排版回归：
/// 每行必须显示歌名 + 歌手，行高与 TrackTile 一致，且不溢出。
void main() {
  final tracks = List<Track>.generate(
    6,
    (i) => Track(
      id: '$i',
      title: '这是一首名字比较长的歌曲第 ${i + 1} 首',
      artists: const ['夏婉安'],
    ),
  );

  Future<void> pump(WidgetTester tester, double width) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: width,
              child: HomeCoverSection(
                title: '榜单',
                items: const [SheetItem(id: 'top1', title: '热歌榜')],
                onMore: () {},
                onOpen: (_) {},
                trackLoader: (_) async => tracks,
                showMore: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('单条目时平铺歌曲显示歌手，且无溢出', (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await pump(tester, 390);

    expect(find.text('夏婉安'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏下同样无溢出', (tester) async {
    tester.view.physicalSize = const Size(1200 * 2, 900 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    await pump(tester, 1200);

    expect(find.text('夏婉安'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}
