import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// 权限检查的行为：未声明的资源被调用时只告警，不阻断。
///
/// 对应规范 4.3 节：当前阶段先观察，后续版本再改为禁止。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String pluginSource({required String permissions}) =>
      '''
pm.definePlugin({
  name: '权限测试',
  version: '1.0.0',
  apiVersion: '2.0.0',
  author: 'pomelo',
  permissions: $permissions,
  capabilities: ['search'],
  sources: [{ key: 't', name: '测试源', qualities: ['128k'] }],
  search: async function (ctx) {
    try {
      await ctx.http.get('http://127.0.0.1:1/none');
    } catch (e) {}
    return { items: [], hasMore: false };
  },
});
''';

  Future<List<String>> runAndCollectLogs(String source) async {
    final logs = <String>[];
    final rt = await PomeloPluginRuntime.create(
      onLog: (tag, message, {level = 'info'}) => logs.add('$level:$message'),
    );
    addTearDown(rt.dispose);
    await rt.loadPlugin(source, name: 'perm');
    await rt.search('x');
    return logs;
  }

  test('未声明 network 时调用 ctx.http：告警但调用成功', () async {
    final logs = await runAndCollectLogs(pluginSource(permissions: '[]'));
    expect(
      logs.any((line) => line.contains('未声明 network 权限')),
      isTrue,
      reason: '未声明的权限应留下警告日志',
    );
  });

  test('声明 network 后调用 ctx.http：不再告警', () async {
    final logs = await runAndCollectLogs(
      pluginSource(permissions: "['network']"),
    );
    expect(
      logs.any((line) => line.contains('未声明 network 权限')),
      isFalse,
      reason: '已声明权限不应产生警告',
    );
  });
}
