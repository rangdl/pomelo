import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quickjs_engine/extensions/xhr.dart';
import 'package:quickjs_engine/quickjs_engine.dart';

/// XHR 扩展的超时行为。
///
/// 回归：Dart 侧曾把 `TimeoutException` 与网络错误一样回灌成
/// `e.toString()`，而 JS 侧的 ontimeout 分支判的是 `error === "timeout"`，
/// 永远不成立——插件的 `xhr.ontimeout` 从未被调用，请求只能靠插件自己的
/// 超时兜底，或者无声挂起。
void main() {
  test('请求超时触发 JS 侧 ontimeout，而不是 onerror', () async {
    // 只接受连接、永不响应的服务端：用来制造真实的读超时。
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close());
    final held = <Socket>[];
    server.listen(held.add);
    addTearDown(() {
      for (final s in held) {
        s.destroy();
      }
    });

    final runtime = QuickJsRuntime2();
    addTearDown(runtime.dispose);
    runtime.enableXhr();

    runtime.evaluate('''
      globalThis.__xhrOutcome = null;
      var xhr = new XMLHttpRequest();
      xhr.open('GET', 'http://127.0.0.1:${server.port}/never');
      xhr.timeout = 800;
      xhr.ontimeout = function () { globalThis.__xhrOutcome = 'timeout'; };
      xhr.onerror = function () { globalThis.__xhrOutcome = 'error'; };
      xhr.send(null);
    ''');

    // 轮询 JS 侧结果：XHR 回灌发生在 Timer.periodic（40ms）里，
    // 不能用 onMessage（与 XHR 扩展的消息通道互不干扰）。
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    String? outcome;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final result = runtime.evaluate('globalThis.__xhrOutcome');
      final value = '${result.stringResult}';
      if (value != 'null' && value.isNotEmpty) {
        outcome = value;
        break;
      }
    }

    expect(
      outcome,
      'timeout',
      reason: '超时后应触发 ontimeout；拿到 error 或 null 都说明回灌类型不对',
    );
  });
}
