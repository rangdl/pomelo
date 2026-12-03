import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/paging/paged_controller.dart';

/// 可控的分页加载器：测试用它决定每一页何时返回、返回什么。
class _ScriptedLoader {
  _ScriptedLoader(this._handler);

  final Future<({List<int> data, bool isEnd})> Function(int page) _handler;
  final List<int> requestedPages = [];

  Future<({List<int> data, bool isEnd})> call(int page) {
    requestedPages.add(page);
    return _handler(page);
  }
}

void main() {
  test('第一页成功后进入 AsyncData，页码与到底标记正确', () async {
    final loader = _ScriptedLoader(
      (page) async => (data: [1, 2], isEnd: false),
    );
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    expect(controller.state, isA<AsyncLoading<PagedState<int>>>());
    await controller.start();

    final state = controller.state;
    expect(state, isA<AsyncData<PagedState<int>>>());
    expect(state.value!.items, [1, 2]);
    expect(state.value!.page, 1);
    expect(state.value!.end, isFalse);
    expect(state.value!.loadingMore, isFalse);
    expect(loader.requestedPages, [1]);
  });

  test('追加下一页会累加条目，空页视为到底', () async {
    final pages = {
      1: (data: [1, 2], isEnd: false),
      2: (data: [3], isEnd: false),
      3: (data: <int>[], isEnd: false), // 空页强制到底
    };
    final loader = _ScriptedLoader((page) async => pages[page]!);
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    await controller.start();
    await controller.load();
    await controller.load();

    final state = controller.state.value!;
    expect(state.items, [1, 2, 3]);
    expect(state.page, 3);
    expect(state.end, isTrue);
    expect(state.hasMore, isFalse);
  });

  test('到底之后不再请求', () async {
    final loader = _ScriptedLoader((page) async => (data: [1], isEnd: true));
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    await controller.start();
    await controller.load();
    await controller.load();

    expect(loader.requestedPages, [1]);
  });

  test('首屏失败进入 AsyncError，重试成功后恢复 AsyncData', () async {
    var shouldFail = true;
    final loader = _ScriptedLoader((page) async {
      if (shouldFail) throw StateError('boom');
      return (data: [1], isEnd: true);
    });
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    await controller.start();
    expect(controller.state, isA<AsyncError<PagedState<int>>>());
    expect(controller.state.error, isA<StateError>());

    shouldFail = false;
    await controller.load();

    expect(controller.state, isA<AsyncData<PagedState<int>>>());
    expect(controller.state.value!.items, [1]);
    expect(loader.requestedPages, [1, 1]);
  });

  test('追加失败保留已加载条目，成功后清空错误', () async {
    var failSecond = true;
    final pages = {
      1: (data: [1, 2], isEnd: false),
      2: (data: [3], isEnd: true),
    };
    final loader = _ScriptedLoader((page) async {
      if (page == 2 && failSecond) throw StateError('network');
      return pages[page]!;
    });
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    await controller.start();
    await controller.load();

    var state = controller.state;
    expect(state, isA<AsyncData<PagedState<int>>>());
    expect(state.value!.items, [1, 2]);
    expect(state.value!.error, isA<StateError>());
    expect(state.value!.loadingMore, isFalse);

    failSecond = false;
    await controller.load();

    state = controller.state;
    expect(state.value!.items, [1, 2, 3]);
    expect(state.value!.error, isNull);
    expect(state.value!.end, isTrue);
  });

  test('并发 load 只发一次请求', () async {
    final completer = Completer<({List<int> data, bool isEnd})>();
    final loader = _ScriptedLoader((page) => completer.future);
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    final first = controller.load();
    final second = controller.load();
    expect(identical(first, second), isTrue);
    expect(loader.requestedPages, [1]);

    completer.complete((data: [1], isEnd: true));
    await first;
    expect(controller.state.value!.items, [1]);
  });

  test('start 会丢弃未完成的旧请求，旧结果不覆盖新数据', () async {
    final slow = Completer<({List<int> data, bool isEnd})>();
    var calls = 0;
    final loader = _ScriptedLoader((page) {
      calls += 1;
      if (calls == 1) return slow.future;
      return Future.value((data: [99], isEnd: true));
    });
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    final stale = controller.start();
    await controller.start(); // 第二次 start 作废第一次
    expect(controller.state.value!.items, [99]);

    slow.complete((data: [1], isEnd: false));
    await stale;
    expect(controller.state.value!.items, [99], reason: '旧请求返回后不得覆盖新状态');
  });

  test('dispose 后迟到的结果不再写状态', () async {
    final completer = Completer<({List<int> data, bool isEnd})>();
    final loader = _ScriptedLoader((page) => completer.future);
    final controller = PagedController<int>(loader.call);

    final pending = controller.start();
    controller.dispose();
    completer.complete((data: [1], isEnd: true));
    await pending; // 不应抛出「在 dispose 后使用」
  });

  test('reset 清空数据且作废旧请求', () async {
    final loader = _ScriptedLoader((page) async => (data: [1], isEnd: true));
    final controller = PagedController<int>(loader.call);
    addTearDown(controller.dispose);

    await controller.start();
    controller.reset();
    expect(controller.state.value!.items, isEmpty);
    expect(controller.state.value!.page, 0);
  });
}
