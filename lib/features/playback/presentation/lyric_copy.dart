import '../data/lrc_parser.dart';

/// 单行歌词的复制文本。
///
/// 与界面显示保持一致：只有当前显示模式包含翻译 / 音译时才带上副标题；
/// 行内按「原文 → 翻译 → 音译」逐行排列。
String lyricLineCopyText(
  LyricLine line, {
  bool includeTranslation = true,
  bool includeRomanization = true,
}) {
  final parts = <String>[];
  final text = line.text.trim();
  if (text.isNotEmpty) parts.add(text);
  if (includeTranslation) {
    final translation = line.translation?.trim() ?? '';
    if (translation.isNotEmpty) parts.add(translation);
  }
  if (includeRomanization) {
    final romanization = line.romanization?.trim() ?? '';
    if (romanization.isNotEmpty) parts.add(romanization);
  }
  return parts.join('\n');
}

/// 整段歌词的复制文本：全部行按顺序拼接，跳过空行。
String lyricAllCopyText(
  List<LyricLine> lines, {
  bool includeTranslation = true,
  bool includeRomanization = true,
}) {
  final out = <String>[];
  for (final line in lines) {
    final text = lyricLineCopyText(
      line,
      includeTranslation: includeTranslation,
      includeRomanization: includeRomanization,
    );
    if (text.isNotEmpty) out.add(text);
  }
  return out.join('\n');
}
