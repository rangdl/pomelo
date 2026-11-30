import '../domain/plugin_record.dart';

/// 插件有效的音源 key：用户手动指定优先，否则用插件自报的值。
///
/// 宿主不内置任何平台名或别名映射：音源标识完全来自插件自身声明
/// （LX 脚本的 sources 键、MusicFree 插件的自定义字段），或由用户手动指定。
/// 推断不出时保留原值，仍可按该值单独兜底。
List<String> effectiveSourceKeys(PluginRecord plugin) {
  final manual = plugin.userSourceKeys;
  if (manual != null && manual.isNotEmpty) return manual;
  return plugin.sourceKeys;
}

/// 插件对外的主音源 key。
///
/// 只有一个 key 时直接采用；声明多个时视为聚合插件，需要条目自带
/// `source` 字段才能确定具体音源，这里返回 null。
String? primarySourceKey(PluginRecord plugin) {
  // PM v1：多源时第一个声明源即主源（未带 source 标记的曲目归属它）。
  if (plugin.isPm && plugin.sources.isNotEmpty) {
    return plugin.sources.first.key;
  }
  final keys = effectiveSourceKeys(plugin);
  return keys.length == 1 ? keys.first : null;
}

/// 音源 key 的展示名。
///
/// 宿主不认识任何平台，直接显示 key 原文。
String sourceKeyLabel(String key) => key;
