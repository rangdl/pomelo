import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/application/plugin_content_service.dart';

void main() {
  test('pluginContentServiceProvider 多次读取复用同一实例', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final first = container.read(pluginContentServiceProvider);
    final second = container.read(pluginContentServiceProvider);
    expect(
      identical(first, second),
      isTrue,
      reason: '歌词缓存与并发去重挂在实例上，每次新建会让它们全部失效',
    );
  });
}
