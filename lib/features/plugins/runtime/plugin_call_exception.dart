/// 插件调用失败的标准错误，宿主按 [code] 决定是否换插件兜底。
///
/// 单独成文件：它跨越运行时边界被播放层、内容服务与测试引用，
/// 放在 worker 实现文件里会让这些调用方被迫依赖整个 isolate 实现。
library;

/// 插件方法调用失败（带标准错误码），用于宿主按 code 决定是否兜底。
class PluginCallException implements Exception {
  PluginCallException(this.message, {this.code, this.retryable = false});

  final String message;
  final String? code;
  final bool retryable;

  @override
  String toString() => message;
}
