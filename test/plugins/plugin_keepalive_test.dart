import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/presentation/plugin_providers.dart';

/// 插件实例回收策略的单测。
///
/// 这里只钉住「谁该常驻」这一条判断，不涉及真实的 Isolate 生命周期：
/// 策略写错的表现是「下次搜索变慢」而非报错，真机上极难察觉。
void main() {
  group('shouldKeepAlive', () {
    test('选中的插件常驻', () {
      expect(
        shouldKeepAlive(pluginId: 'pm.a', selectedPluginId: 'pm.a'),
        isTrue,
      );
    });

    test('未选中的插件按闲置回收', () {
      expect(
        shouldKeepAlive(pluginId: 'pm.a', selectedPluginId: 'pm.b'),
        isFalse,
      );
    });

    test('没有选中任何插件时，全部按闲置回收', () {
      expect(
        shouldKeepAlive(pluginId: 'pm.a', selectedPluginId: null),
        isFalse,
      );
      expect(shouldKeepAlive(pluginId: 'pm.a', selectedPluginId: ''), isFalse);
    });

    test('插件 id 精确匹配，不做前缀/模糊判断', () {
      expect(
        shouldKeepAlive(pluginId: 'pm.a', selectedPluginId: 'pm.ab'),
        isFalse,
      );
    });
  });
}
