import 'plugin_record.dart';
import 'source_keys.dart';

/// 给插件返回的条目打上来源标记。
///
/// - `_pluginId`：来源插件 id，用于找回原插件解析播放地址；
/// - `_sourceKey`：音源标识，用于跨插件兜底匹配；
/// - `platform`：公开字段，与 MusicFree 一致（官方用 `resetMediaItem` 写入），
///   插件会拿它做逻辑分支或缓存 key，缺失时行为可能与官方不同。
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
  final identity = _pmIdentity(item, plugin, key);
  return {
    ...item,
    // 搜索接口常把命中关键词包成 <em>…</em>（酷狗、咪咕都有），
    // 不清掉会直接显示成歌名的一部分。所有条目都经过这里，统一处理。
    if (item['title'] != null) 'title': stripMarkup('${item['title']}'),
    if (item['artist'] != null) 'artist': stripMarkup('${item['artist']}'),
    if (item['album'] != null) 'album': stripMarkup('${item['album']}'),
    // 以来源插件为准覆盖：跨插件兜底时条目可能带着上一跳的 platform。
    'platform': plugin.platform,
    '_pluginId': plugin.id,
    if (key != null && key.isNotEmpty) '_sourceKey': key,
    // ignore: use_null_aware_elements
    if (identity != null) '_identity': identity,
  };
}


/// 去掉搜索结果里的高亮标签（`<em>`、`<b>` 等）与常见 HTML 实体。
///
/// 各平台搜索接口会把命中的关键词包一层标签返回，例如酷狗的
/// `<em>晴天</em>`。宿主不做去标签的话，这些标签会原样出现在歌名/歌手/
/// 专辑上，看起来像乱码。
String stripMarkup(String value) {
  if (value.isEmpty || !value.contains('<') && !value.contains('&')) {
    return value;
  }
  var out = value.replaceAll(RegExp(r'<[^>]{1,40}>'), '');
  out = out
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
  return out.trim();
}

/// PM 的曲目身份：shared 源跨插件合并，private 源只在本插件内唯一。
///
/// 非 PM 插件返回 null，保持老格式的去重 key 完全不变。
String? _pmIdentity(
  Map<String, dynamic> item,
  PluginRecord plugin,
  String? key,
) {
  if (!plugin.isPm) return null;
  final id = item['id'];
  if (id == null || '$id'.trim().isEmpty) return null;
  if (key == null || key.isEmpty) return null;
  return plugin.isSharedSourceKey(key)
      ? '$key:$id'
      : '${plugin.id}:$key:$id';
}

/// 给**非曲目**条目（歌单 / 专辑 / 歌手）打来源标记。
///
/// 官方 `resetMediaItem` 对搜索返回的所有类型都写入 `platform`，不只是曲目。
/// 这类条目只用于展示与进入详情，不参与取链兜底，因此不写 `_sourceKey`。
Map<String, dynamic> tagItemOrigin(
  Map<String, dynamic> item,
  PluginRecord plugin,
) {
  return {...item, 'platform': plugin.platform, '_pluginId': plugin.id};
}

/// 去掉宿主内部标记，还原成插件认识的原始条目。
///
/// `platform` 是 MusicFree 的公开契约字段，不属于宿主内部标记，必须保留：
/// 官方在调用插件前也会把它写进 mediaItem。
Map<String, dynamic> stripTrackOrigin(Map<String, dynamic> item) {
  return Map<String, dynamic>.from(item)
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('_identity')
    ..remove('lxSource');
}
