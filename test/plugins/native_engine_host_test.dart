import 'package:flutter_test/flutter_test.dart';
import 'package:quickjs_engine/quickjs_engine.dart';

/// 原生引擎宿主（大栈线程 + 统一 invoke）的直接单测。
///
/// 不经过插件 worker / 兼容层，直接验证 FFI 通道的求值、Promise 驱动与
/// `JS_SetInterruptHandler` 超时打断。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  int createEngine() {
    return PomeloEngine.create(
      pluginId: 'native-host-test',
      config: const {
        'stackSize': 16 * 1024 * 1024,
        'memoryLimit': 0,
        'bridgePort': 0,
        'pushPort': 0,
      },
    );
  }

  test('同步求值 / Promise / 定时器', () {
    final id = createEngine();
    addTearDown(() => PomeloEngine.destroy(id));

    final sum = PomeloEngine.invoke(id, '1 + 1');
    expect(sum.ok, isTrue, reason: sum.error);
    expect(sum.value, 2);

    final promise = PomeloEngine.invoke(
      id,
      'Promise.resolve(42)',
      timeoutMs: 5000,
    );
    expect(promise.ok, isTrue, reason: promise.error);
    expect(promise.value, 42);

    final timer = PomeloEngine.invoke(
      id,
      'new Promise(function (resolve) { setTimeout(function () { resolve("ok"); }, 30); })',
      timeoutMs: 5000,
    );
    expect(timer.ok, isTrue, reason: timer.error);
    expect(timer.value, 'ok');
  });

  test('死循环被 interrupt handler 打断并返回 TIMEOUT', () {
    final id = createEngine();
    addTearDown(() => PomeloEngine.destroy(id));

    final started = DateTime.now();
    final result = PomeloEngine.invoke(id, 'while (true) {}', timeoutMs: 300);
    expect(result.ok, isFalse);
    expect(result.code, 'TIMEOUT');
    expect(
      DateTime.now().difference(started).inSeconds,
      lessThan(5),
      reason: '超时应由 JS 中断处理器打断，而不是等到外层硬超时',
    );

    // 打断后引擎仍可继续使用。
    final after = PomeloEngine.invoke(id, '6 * 7');
    expect(after.ok, isTrue, reason: after.error);
    expect(after.value, 42);
  });
}
