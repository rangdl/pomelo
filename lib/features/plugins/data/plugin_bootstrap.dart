import '../data/plugin_repository.dart';

/// 启动时的插件初始化。
///
/// 不再内置任何插件：宿主不携带任何平台知识或示例脚本，插件完全由用户
/// 自行安装。这里只做老数据的兼容归一化。
Future<void> preparePluginRepository(PluginRepository repo) async {
  // 老数据可能残留已废弃的「官方」类型：统一按实际来源归类。
  // 这一步只做内存/落盘标记，不会安装或改动插件内容。
  await repo.normalizeOrigins();
}
