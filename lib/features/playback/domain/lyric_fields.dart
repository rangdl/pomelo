/// 歌词字段解析（纯函数，不做网络请求）。
///
/// 与 MusicFree 官方保持一致的两条规则：
/// 1. 条目自带的歌词优先于插件 `getLyric`（官方 `musicItem.rawLrc` 是第一步）；
/// 2. 返回值可能是字符串，也可能是 `{rawLrc, translation}`；官方已废弃的
///    `lrc` 字段可能是**歌词文本**，也可能是**歌词 URL**——URL 的下载由调用方
///    处理，这里只负责把候选值挑出来。
library;

/// 尚未解析 URL 的歌词草稿。
class LyricDraft {
  const LyricDraft(this.main, {this.translation});

  /// 歌词原文（可能是 LRC 文本，也可能是 URL）。
  final String main;

  /// 翻译（官方语义：同样是带时间戳的 LRC 文本）。
  final String? translation;

  bool get isEmpty => main.trim().isEmpty;
}

/// 从条目里取自带歌词。
///
/// 优先级：`lyric`（可能是 `{rawLrc, translation}` 对象）→ `rawLrc`（原始 LRC
/// 文本）→ `lrc`（官方已废弃，文本或 URL）。都没有时返回 null。
LyricDraft? embeddedLyric(Map<String, dynamic> item) {
  for (final key in const ['lyric', 'rawLrc', 'lrc']) {
    final value = item[key];
    if (value == null) continue;
    if (value is String && value.trim().isEmpty) continue;
    if (value is Map && value.isEmpty) continue;
    final draft = parseLyricPayload(value);
    if (draft != null) return draft;
  }
  return null;
}

/// 解析插件 `getLyric` 的返回值。
///
/// 兼容：纯字符串、`{rawLrc, translation}`、`{lyric}`、`{lrc}`、`{content}`、
/// `{translation|trans}`（只有翻译时按原文处理，与官方一致）。
LyricDraft? parseLyricPayload(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    return raw.trim().isEmpty ? null : LyricDraft(raw);
  }
  if (raw is! Map) return null;
  final main = _firstString(raw, const ['lyric', 'rawLrc', 'lrc', 'content']);
  final trans = _firstString(raw, const ['translation', 'trans']);
  if (main == null && trans == null) return null;
  if (main == null) return LyricDraft(trans!);
  return LyricDraft(main, translation: trans);
}

/// 取第一个非空字符串字段，支持嵌套一层 Map（部分插件返回 `{lyric: {rawLrc}}`）。
String? _firstString(Map raw, List<String> keys) {
  for (final key in keys) {
    final v = raw[key];
    if (v is String && v.trim().isNotEmpty) return v;
    if (v is Map) {
      final inner = _firstString(v, keys);
      if (inner != null) return inner;
    }
  }
  return null;
}
