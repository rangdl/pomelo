import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// 验证运行时超时被杀后进入「已释放」态并触发致命回调（上层据此重建），
/// 而不是停在「所有调用都抛已关闭」的假死状态。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = r'''
module.exports = {
  platform: 'zombie-test',
  version: '1.0.0',
  // 同步死循环：卡死 worker 的事件循环，连内部轮询都跑不了，
  // 只能由宿主侧超时并 kill isolate（真正的「僵尸运行时」场景）。
  search: () => { while (true) {} },
};
''';

  test('调用超时后运行时被标记释放并回调 onFatalClose', () async {
    final rt = await PomeloPluginRuntime.create();
    var fatal = false;
    rt.onFatalClose = () => fatal = true;
    await rt.loadPlugin(source, name: 'zombie-test');

    // 用一个短的宿主调用验证：直接走底层 invoke 并用短超时，
    // 让「宿主 timeout」先于「worker 内部轮询」触发 → 杀 isolate。
    await expectLater(
      rt.invoke('search', const ['a'], timeout: const Duration(seconds: 1)),
      throwsA(isA<Object>()),
    );

    // close 是异步的（等 dispose 回执最多 2s）；给回调落定一点时间。
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(fatal, isTrue, reason: '超时关闭应触发 onFatalClose 以便重建');

    // 之后再调用应明确报错，而不是静默返回空。
    await expectLater(rt.search('b'), throwsA(isA<StateError>()));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
