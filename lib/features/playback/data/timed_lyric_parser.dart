import 'lrc_parser.dart';

/// KRC / YRC 原始逐字格式的解析。
///
/// 这两种是平台私有的行级 + 字级格式，插件解密后**原样透传**，由这里解析。
/// 不在插件里转成增强 LRC 的原因：转换会丢字段（第一版就把逐字时长丢了），
/// 而且每接一个音源都要再写一遍转换逻辑。
///
/// 共同点与差异（都是实测确认的）：
///
/// | | 行首 | 字标签 | 字时间 | 一个标签 |
/// |---|---|---|---|---|
/// | KRC | `[start,dur]` | `<offset,dur,prop>` | **相对行首** | 可多字符 |
/// | YRC | `[start,dur]` | `(start,dur,prop)` | **绝对** | 可多字符 |
///
/// 「一个标签可多字符」很容易写错：实测 YRC 里有 `(13570,270,0)EAS `、
/// `(13840,270,0)MUSIC `，KRC 里有 `<0,300,0>Single `。按字符切会把这些
/// 拆成多个字，逐字扫光就会在一个词里乱跳。
abstract final class TimedLyricParser {
  /// KRC 明文 → 歌词行。
  static List<LyricLine> parseKrc(String raw) =>
      _parse(raw, _krcTiming, relativeToLine: true);

  /// YRC 明文 → 歌词行。
  static List<LyricLine> parseYrc(String raw) =>
      _parse(raw, _yrcTiming, relativeToLine: false);

  /// 行首时间戳：`[start_ms,duration_ms]`。KRC 与 YRC 相同。
  static final RegExp _lineTag = RegExp(r'^\[(\d+),(\d+)\](.*)$');

  /// 元数据行：`[id:` / `[ar:` / `[language:` 等。这类行没有行首时间戳，
  /// 但也不会匹配 [_lineTag]，所以下面直接用 `_lineTag` 过滤即可。
  static final RegExp _metadataTag = RegExp(r'^\[[A-Za-z][A-Za-z0-9_]*:');

  /// 字标签里的时间对：KRC 是 `<offset,dur[,prop]>`，YRC 是 `(start,dur[,prop])`。
  static final RegExp _krcTiming = RegExp(r'<(-?\d+),(-?\d+)(?:,-?\d+)?>');
  static final RegExp _yrcTiming = RegExp(r'\((-?\d+),(-?\d+)(?:,-?\d+)?\)');

  /// 解析实现。两种格式只差「字标签正则」与「字时间是相对还是绝对」。
  static List<LyricLine> _parse(
    String raw,
    RegExp wordTag, {
    required bool relativeToLine,
  }) {
    if (raw.trim().isEmpty) return const [];
    final lines = <LyricLine>[];

    for (final rawLine in raw.split('\n')) {
      // KRC 明文首行常带 UTF-8 BOM，而 Dart 的 trim() 不剥 U+FEFF
      // （它不是空白字符）。不去掉的话首行会匹配不上行首时间戳。
      final line = rawLine.replaceFirst('﻿', '').trim();
      if (line.isEmpty) continue;
      if (_metadataTag.hasMatch(line)) continue;

      final m = _lineTag.firstMatch(line);
      if (m == null) continue;
      final lineStart = int.tryParse(m.group(1) ?? '');
      if (lineStart == null) continue;
      final rest = m.group(3) ?? '';

      final words = _parseWords(
        rest,
        wordTag,
        lineStart: lineStart,
        relativeToLine: relativeToLine,
      );

      if (words.isEmpty) {
        // 没有字标签：整行当纯文本。空文本行保留为占位（间奏 / 显式留白），
        // 丢掉会让下一句提前顶上，滚动节奏会错位。
        final text = rest.trim();
        lines.add(
          LyricLine(
            Duration(milliseconds: lineStart),
            text.isEmpty ? ' ' : text,
          ),
        );
        continue;
      }

      // 行文本必须由字拼出来：折行预算按 text 算、绘制按 words 画，
      // 两者不同源时行宽会错位。
      final text = words.map((w) => w.text).join();
      lines.add(
        LyricLine(Duration(milliseconds: lineStart), text, words: words),
      );
    }

    lines.sort((a, b) => a.time.compareTo(b.time));
    return lines;
  }

  /// 从行内文本抽字。
  ///
  /// [relativeToLine] 为真时（KRC），字标签里的第一个数字是**相对行首的
  /// 偏移**，要加 [lineStart]；为假时（YRC）本身就是绝对时间。
  ///
  /// 时长用标签里的**真实值**：这是原曲作者标注的演唱时长，比「到下一个字
  /// 起点的距离」可靠——后者对行末字无解（没有下一个字），也会把字间间隔
  /// 算进前一个字。
  static List<LyricWord> _parseWords(
    String rest,
    RegExp wordTag, {
    required int lineStart,
    required bool relativeToLine,
  }) {
    final matches = wordTag.allMatches(rest).toList();
    if (matches.isEmpty) return const [];

    final words = <LyricWord>[];
    for (var i = 0; i < matches.length; i++) {
      final m = matches[i];
      final rawTime = int.tryParse(m.group(1) ?? '');
      if (rawTime == null) continue;
      final duration = int.tryParse(m.group(2) ?? '') ?? 0;

      // 字文本 = 当前标签结束 → 下一个标签开始（或行尾）。
      // 一个标签可以覆盖多个字符（`EAS ` / `MUSIC `），这里整段取走。
      final textEnd = i + 1 < matches.length
          ? matches[i + 1].start
          : rest.length;
      final text = rest.substring(m.end, textEnd);
      if (text.isEmpty) continue; // 行尾的纯结束时间戳标记

      final abs = relativeToLine ? lineStart + rawTime : rawTime;
      words.add(
        LyricWord(
          Duration(milliseconds: abs),
          text,
          duration: duration > 0
              ? Duration(milliseconds: duration)
              : Duration.zero,
        ),
      );
    }
    return words;
  }
}
