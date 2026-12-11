import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/track.dart';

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
