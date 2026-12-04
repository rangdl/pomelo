import 'dart:async';
import 'dart:io';

import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// 全局测试配置。
///
/// 插件运行时创建实例时会调用 `getApplicationSupportDirectory()` 计算
/// `ctx.storage` 的存储目录，单测里没有平台通道会直接抛
/// MissingPluginException。这里统一指向一个临时目录；需要自定义路径的
/// 用例仍可在自己的 setUp 里覆盖 [PathProviderPlatform.instance]。
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final dir = await Directory.systemTemp.createTemp('pomelo_test_support_');
  PathProviderPlatform.instance = _TempPathProvider(dir.path);
  try {
    await testMain();
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响测试结果。
    }
  }
}

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}
