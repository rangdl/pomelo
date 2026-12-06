import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/home/presentation/cover_grid.dart';
import 'package:pomelo/shared/models/media_item.dart';

/// 首页封面网格的截断行为：首页每组最多铺两行，完整页要全铺开。
void main() {
  List<MediaItem> build(int count) => List<MediaItem>.generate(
    count,
    (i) => SheetItem(id: '$i', title: '条目 $i', description: '共 ${i + 1} 首'),
  );

  Future<void> pump(WidgetTester tester, {required int? maxRows}) async {
    tester.view.physicalSize = const Size(390 * 3, 844 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CoverGrid(
            items: build(9),
            maxRows: maxRows,
            onOpen: (_) {},
            trackLoader: (_) async => const [],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('maxRows: 2 时只铺两行，多余的留给「更多」', (tester) async {
    await pump(tester, maxRows: 2);
    // compact 窗口 3 列 × 2 行 = 6 个。
    expect(find.byType(InkWell), findsNWidgets(6));
  });

  testWidgets('maxRows: null 时全部铺开（完整页不截断）', (tester) async {
    await pump(tester, maxRows: null);
    expect(find.byType(InkWell), findsNWidgets(9));
  });
}
