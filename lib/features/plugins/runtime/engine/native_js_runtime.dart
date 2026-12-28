import 'dart:convert';

import 'package:quickjs_engine/quickjs_engine.dart';

/// 插件 worker 内使用的原生引擎 JS 句柄。
///
/// 所有 `evaluate` 都是一次阻塞 FFI `invoke`，真正执行发生在原生大栈线程上；
/// worker isolate 只负责协议转发。`executePendingJob` 由 native 侧在每次
/// invoke 里自动推进，这里保留空实现以兼容旧调用点。
class NativeJsRuntime {
  NativeJsRuntime({
    required String pluginId,
    required int bridgePort,
    required int pushPort,
    int stackSize = 16 * 1024 * 1024,
    int? memoryLimit,
  }) : _engineId = PomeloEngine.create(
         pluginId: pluginId,
         config: {
           'stackSize': stackSize,
           'memoryLimit': memoryLimit ?? 0,
           'bridgePort': bridgePort,
           'pushPort': pushPort,
         },
       );

  final int _engineId;
  bool _disposed = false;

  int get engineId => _engineId;

  bool get disposed => _disposed;

  JsEvalResult evaluate(
    String code, {
    String? sourceUrl,
    int timeoutMs = 30000,
  }) {
    if (_disposed) {
      return JsEvalResult('引擎已销毁', null, isError: true);
    }
    final res = PomeloEngine.invoke(_engineId, code, timeoutMs: timeoutMs);
    if (!res.ok) {
      return JsEvalResult(res.error ?? 'JS 执行失败', res.error, isError: true);
    }
    final value = res.value;
    String stringResult;
    if (value == null) {
      stringResult = 'null';
    } else if (value is String) {
      stringResult = value;
    } else if (value is Map || value is List) {
      stringResult = jsonEncode(value);
    } else {
      stringResult = '$value';
    }
    return JsEvalResult(stringResult, value);
  }

  void executePendingJob() {
    // native invoke 内部已推进微任务 / 定时器 / 异步回调。
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    PomeloEngine.destroy(_engineId);
  }
}
