import 'plugin_record.dart';
import 'source_keys.dart';

/// 给插件返回的条目打上来源标记。
///
/// - `_pluginId`：来源插件 id，用于找回原插件解析播放地址；
/// - `_sourceKey`：音源标识，用于跨插件兜底匹配。
///
/// 音源标识完全取自插件自己的声明：条目自带 `source` 时以它为准（聚合插件
/// 一个插件覆盖多个平台），否则用插件声明的唯一 key。宿主不做任何平台名推断。
///
/// 所有产出条目的路径（搜索/榜单/歌单/歌手）都必须走这里，避免出现
/// "能搜不能播"的孤儿条目。
Map<String, dynamic> tagTrackOrigin(
  Map<String, dynamic> item,
  PluginRecord plugin,
) {
  final rawSource = item['source'];
  final itemKey = rawSource is String && rawSource.isNotEmpty
      ? rawSource
      : null;
  final key = itemKey ?? primarySourceKey(plugin);
  return {
    ...item,
    '_pluginId': plugin.id,
    if (key != null && key.isNotEmpty) '_sourceKey': key,
  };
}

/// 去掉宿主内部标记，还原成插件认识的原始条目。
Map<String, dynamic> stripTrackOrigin(Map<String, dynamic> item) {
  return Map<String, dynamic>.from(item)
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('lxSource');
}
