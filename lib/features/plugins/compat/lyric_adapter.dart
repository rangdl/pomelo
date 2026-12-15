import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/track.dart';

/// 解析插件 `search({type:'lyric'})` 返回的一条候选。
///
/// 只取宿主会用的字段；插件私域数据（`extra`）原样保留，取词时回传。
/// 缺 `id` 的条目直接丢弃：没有 id 就没法让用户「记住选了哪一版」。
///
/// 返回 null 表示这条不可用（不是错误，过滤掉即可）。
LyricCandidate? lyricCandidateFromPlugin(
  dynamic raw, {
  required String pluginId,
}) {
  if (raw is! Map) return null;
  final id = _scalarString(raw['id']);
  if (id == null || id.isEmpty) return null;

  final extraRaw = raw['extra'];
  final extra = <String, Object?>{};
  if (extraRaw is Map) {
    for (final entry in extraRaw.entries) {
      extra['${entry.key}'] = entry.value;
    }
  }

  final duration = _seconds(raw['duration']);
  final score = _intOf(raw['score']);
  final tags = <String>[];
  final rawTags = raw['tags'];
  if (rawTags is List) {
    for (final tag in rawTags) {
      final text = _scalarString(tag);
      if (text != null && text.trim().isNotEmpty) tags.add(text.trim());
    }
  }

  final artists = <String>[];
  final rawArtists = raw['artists'];
  if (rawArtists is List) {
    for (final artist in rawArtists) {
      final text = _scalarString(artist);
      if (text != null && text.trim().isNotEmpty) artists.add(text.trim());
    }
  } else {
    // 单字符串也接受（部分插件会写 `artists: '周杰伦'`）。
    final single = _scalarString(rawArtists);
    if (single != null && single.trim().isNotEmpty) artists.add(single.trim());
  }

  // 条目自带歌词时不需要再问插件，pluginId 按约定置空。
  final embedded = embeddedLyricOf(raw);
  return LyricCandidate(
    id: id,
    pluginId: embedded == null ? pluginId : '',
    title: _scalarString(raw['title']),
    artists: artists,
    duration: duration,
    score: score,
    tags: tags,
    extra: extra,
    embedded: embedded,
  );
}

/// 解析插件 `getLyric` 的返回值，归一成宿主 [LyricDoc]。
///
/// 兼容：纯字符串、`{rawLrc, translation}`、`{lyric}`、`{lrc}`、`{content}`、
/// `{translation|trans}`（只有翻译时按原文处理，与 MusicFree 一致）、
/// `{wordByWord|wordByWordLrc}`（逐字增强 LRC，可选）。
LyricDoc? lyricFromPlugin(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    final text = raw.trim();
    return text.isEmpty ? null : LyricDoc(content: text);
  }
  if (raw is! Map) return null;
  final main = _firstString(raw, const ['lyric', 'rawLrc', 'lrc', 'content']);
  final trans = _firstString(raw, const ['translation', 'trans', 'tlyric']);
  final roma = _firstString(raw, const ['romanization', 'roma', 'romalrc']);
  final words = _firstString(raw, const ['wordByWord', 'wordByWordLrc']);
  if (main == null && trans == null) {
    // 只有逐字歌词没有行级歌词：把逐字文本当原文用，解析器会同时产出
    // 行级文本与逐字时间轴，不会丢内容。
    if (words == null) return null;
    return LyricDoc(content: words, wordByWord: words);
  }
  if (main == null) return LyricDoc(content: trans!);
  return LyricDoc(
    content: main,
    translation: trans,
    romanization: roma,
    wordByWord: words,
  );
}

/// 从曲目条目里取插件自带的歌词。
///
/// 优先级：`lyric`（可能是 `{rawLrc, translation}` 对象）→ `rawLrc`（LRC 文本）
/// → `lrc`（已废弃，文本或 URL）。都没有时返回 null。
LyricDoc? embeddedLyricOf(Map raw) {
  for (final key in const ['lyric', 'rawLrc', 'lrc']) {
    final value = raw[key];
    if (value == null) continue;
    if (value is String && value.trim().isEmpty) continue;
    if (value is Map && value.isEmpty) continue;
    final doc = lyricFromPlugin(value);
    if (doc != null && !doc.isEmpty) return doc;
  }
  return null;
}

/// 宿主曲目自带的歌词（插件在搜索/详情阶段就回填进来的）。
///
/// 兼容层对外只暴露这个「宿主模型进、宿主模型出」的入口：
/// 播放层与 runtime 都不需要碰 [Track.raw]，格式变化只影响本文件。
LyricDoc? embeddedLyricOfTrack(Track track) => embeddedLyricOf(track.raw);

/// 取第一个非空字符串字段，支持嵌套一层 Map（部分插件返回 `{lyric: {rawLrc}}`）。
String? _firstString(Map raw, List<String> keys) {
  for (final key in keys) {
    final value = raw[key];
    if (value is String && value.trim().isNotEmpty) return value;
    if (value is Map) {
      final inner = _firstString(value, keys);
      if (inner != null) return inner;
    }
  }
  return null;
}

/// 把标量转成字符串（数字 id 在 JS 侧很常见，`String(34988004)` 不该丢）。
String? _scalarString(dynamic value) {
  if (value == null) return null;
  if (value is String) return value;
  if (value is num || value is bool) return '$value';
  return null;
}

/// 解析时长（秒）。插件也可能给毫秒——大于 10000 的当作毫秒处理。
///
/// 一首歌不可能超过 10000 秒（2.7 小时），所以这个阈值足够区分：
/// 酷狗给的是毫秒（269000），而宿主契约约定的是秒（269）。
Duration? _seconds(dynamic value) {
  final raw = value is num
      ? value.toDouble()
      : double.tryParse('${value ?? ''}');
  if (raw == null || raw <= 0) return null;
  final seconds = raw > 10000 ? raw / 1000 : raw;
  return Duration(milliseconds: (seconds * 1000).round());
}

int? _intOf(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse('${value ?? ''}');
}
