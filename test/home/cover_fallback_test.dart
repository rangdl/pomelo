import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/home/presentation/cover_grid.dart';
import 'package:pomelo/shared/widgets/cover_image.dart';
import 'package:pomelo/shared/models/media_item.dart';
import 'package:pomelo/shared/models/track.dart';

/// 条目自带封面为空时，卡片应回落到集合内首曲的封面。
///
/// 酷狗概念版 getRecommend 返回的「最近收听」只有标题、没有 cover，
/// 首页这块之前一直显示默认占位图。
void main() {
  Future<int> pump(WidgetTester tester, {required List<Track> tracks}) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    var requests = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 390,
            child: CoverGrid(
              items: const [
                SheetItem(id: 'history', title: '最近收听', description: '最近播放的歌曲'),
                SheetItem(
                  id: 'fav',
                  title: '我喜欢',
                  description: '共 64 首',
                  artwork: 'https://img.example/fav.jpg',
                ),
              ],
              onOpen: (_) {},
              trackLoader: (_) async {
                requests++;
                return tracks;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return requests;
  }

  testWidgets('无封面条目用首曲封面兜底，有封面的条目不再多请求', (tester) async {
    final requests = await pump(
      tester,
      tracks: [
        Track(
          id: '1',
          title: '歌名',
          artists: const ['歌手'],
          artwork: 'https://img.example/first.jpg',
        ),
      ],
    );
    // 只有「最近收听」缺封面会触发兜底；「我喜欢」自带 cover 不应再请求。
    expect(requests, 1);

    final urls = tester
        .widgetList<CoverImage>(find.byType(CoverImage))
        .map((w) => w.url)
        .toList();
    expect(urls, contains('https://img.example/first.jpg'));
  });

  testWidgets('首曲也没有封面时保持占位图，不抛异常', (tester) async {
    final requests = await pump(
      tester,
      tracks: const [
        Track(id: '1', title: '歌名', artists: ['歌手']),
      ],
    );
    expect(requests, 1);
    expect(tester.takeException(), isNull);
  });
}
