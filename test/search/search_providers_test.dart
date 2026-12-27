import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/domain/plugin_record.dart';
import 'package:pomelo/features/search/presentation/search_providers.dart';

PluginRecord _plugin(String id) => PluginRecord(
  id: id,
  name: id,
  platform: id,
  version: '1.0.0',
  source: '',
  supportedMethods: const ['search'],
);

/// 搜索状态层：autoDispose 后在途请求返回不能向已释放的 provider 写状态。
void main() {
  test('聚合搜索在途时离开搜索页（provider 已释放）不抛异常', () async {
    final completer = Completer<({List<Object> data, bool isEnd})>();
    final container = ProviderContainer(
      overrides: [
        pluginSearchInvokerProvider.overrideWithValue(
          (plugin, {required query, required page, required type}) =>
              completer.future,
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(searchResultsProvider, (_, _) {});
    final ctrl = container.read(searchResultsProvider.notifier);
    final pending = ctrl.searchAll([_plugin('p1')], '晴天');
    await Future<void>.delayed(Duration.zero);

    // 离开搜索页：取消监听触发 autoDispose，再放行在途请求。
    sub.close();
    await container.pump();
    completer.complete((data: const <Object>[], isEnd: true));

    await expectLater(pending, completes);
  });

  test('单插件搜索在途时 provider 已释放不抛异常', () async {
    final completer = Completer<({List<Object> data, bool isEnd})>();
    final container = ProviderContainer(
      overrides: [
        pluginSearchInvokerProvider.overrideWithValue(
          (plugin, {required query, required page, required type}) =>
              completer.future,
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(searchResultsProvider, (_, _) {});
    final ctrl = container.read(searchResultsProvider.notifier);
    final pending = ctrl.search(_plugin('p1'), '晴天');
    await Future<void>.delayed(Duration.zero);

    sub.close();
    await container.pump();
    completer.complete((data: const <Object>[], isEnd: true));

    await expectLater(pending, completes);
  });
}
