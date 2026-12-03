import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/paging/paged_controller.dart';
import 'package:pomelo/shared/widgets/paged_view.dart';

Widget _host(PagedController<int> controller) => MaterialApp(
  home: Scaffold(
    body: PagedView<int>(
      controller: controller,
      empty: const Text('空数据'),
      builder: (context, state) => Column(
        children: [
          for (final item in state.items) Text('item-$item'),
          PagedFooter<int>(controller: controller, state: state),
        ],
      ),
    ),
  ),
);

void main() {
  testWidgets('首屏加载中显示进度圈', (tester) async {
    final controller = PagedController<int>(
      (page) => Completer<({List<int> data, bool isEnd})>().future,
    );
    addTearDown(controller.dispose);
    controller.start();
    await tester.pumpWidget(_host(controller));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
  });

  testWidgets('首屏失败显示错误与重试，点重试后恢复列表', (tester) async {
    var fail = true;
    final controller = PagedController<int>((page) async {
      if (fail) throw StateError('boom');
      return (data: [1], isEnd: true);
    });
    addTearDown(controller.dispose);
    await controller.start();
    await tester.pumpWidget(_host(controller));
    expect(find.text('加载失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    fail = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('item-1'), findsOneWidget);
    expect(find.text('加载失败'), findsNothing);
  });

  testWidgets('无数据时显示传入的空态', (tester) async {
    final controller = PagedController<int>(
      (page) async => (data: <int>[], isEnd: true),
    );
    addTearDown(controller.dispose);
    await controller.start();
    await tester.pumpWidget(_host(controller));
    expect(find.text('空数据'), findsOneWidget);
  });

  testWidgets('有数据时渲染条目与「加载更多」，追加失败保留条目并可重试', (tester) async {
    var failSecond = true;
    final controller = PagedController<int>((page) async {
      if (page == 1) return (data: [1, 2], isEnd: false);
      if (failSecond) throw StateError('network');
      return (data: [3], isEnd: true);
    });
    addTearDown(controller.dispose);
    await controller.start();
    await tester.pumpWidget(_host(controller));
    expect(find.text('item-1'), findsOneWidget);
    expect(find.text('item-2'), findsOneWidget);
    expect(find.text('加载更多'), findsOneWidget);

    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    // 追加失败：已有条目仍在，底部给出重试。
    expect(find.text('item-1'), findsOneWidget);
    expect(find.textContaining('network'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    failSecond = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('item-3'), findsOneWidget);
    expect(find.text('加载更多'), findsNothing);
  });
}
