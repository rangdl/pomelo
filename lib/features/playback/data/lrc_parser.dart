/// LRC 歌词解析。
///
/// 支持：
///   - 标准行时间标签 `[mm:ss.xxx]` / `[mm:ss.xx]` / `[mm:ss]`
///   - 一行多时间标签（同一句重复出现）
///   - 增强逐字歌词 `<mm:ss.xxx>字`：解析出每字的起止时间，供逐字高亮使用；
///     同时把片段拼成整行文本，行级渲染路径完全不受影响
///   - 元信息行 `[ti:]` `[ar:]` 等忽略
///   - 翻译歌词：单独一段 LRC，按时间戳对齐到主歌词行
class LyricWord {
  const LyricWord(this.time, this.text, {this.duration = Duration.zero});

  /// 该字的起始时间（绝对时间，相对歌曲起点）。
  final Duration time;

  /// 该字的文本（可能是单个汉字，也可能是英文单词或空白）。
  final String text;

  /// 该字的持续时长；增强 LRC 不携带时长时为 [Duration.zero]，
  /// 渲染层应退化为「到下一个字为止」。
  final Duration duration;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LyricWord &&
          time == other.time &&
          text == other.text &&
          duration == other.duration;

  @override
  int get hashCode => Object.hash(time, text, duration);

  @override
  String toString() => 'LyricWord($time, "$text", $duration)';
}

class LyricLine {
  const LyricLine(
    this.time,
    this.text, {
    this.translation,
    this.romanization,
    this.words = const [],
  });

  final Duration time;
  final String text;

  /// 该行的翻译；没有翻译或对不上时间戳时为 null。
  final String? translation;

  /// 该行的音译 / 罗马音；没有时为 null。
  ///
  /// 与 [translation] 独立：日语歌常常两者都有，显示模式要能分别开关。
  final String? romanization;

  /// 逐字时间轴；行内没有增强标签时为空列表。
  ///
  /// 非空即表示这一行可以逐字高亮。[text] 始终是 [words] 的文本拼接，
  /// 两者同源——只填其一会让折行预算和实际绘制错位。
  final List<LyricWord> words;

  /// 该行是否有逐字时间轴。
  bool get hasWordTiming => words.isNotEmpty;

  /// 行结束时间：下一个字的起点，或最后一个字加上它的时长。
  Duration get endTime {
    if (words.isEmpty) return time;
    final last = words.last;
    return last.duration > Duration.zero
        ? last.time + last.duration
        : last.time;
  }

  /// 附上翻译，保留其余字段（包括逐字时间轴与音译）。
  LyricLine withTranslation(String? value) => LyricLine(
    time,
    text,
    translation: value,
    romanization: romanization,
    words: words,
  );

  /// 附上音译，保留其余字段。
  LyricLine withRomanization(String? value) => LyricLine(
    time,
    text,
    translation: translation,
    romanization: value,
    words: words,
  );
}

class LrcParser {
  static List<LyricLine> parse(
    String raw, {
    String? translation,
    String? romanization,
    String? wordByWord,
  }) {
    // 逐字歌词优先：它与主歌词同源、时间轴更细，翻译与音译仍按时间戳对齐。
    final wordLines = wordByWord == null
        ? const <LyricLine>[]
        : parseLines(wordByWord);
    var lines = wordLines.isNotEmpty ? wordLines : parseLines(raw);
    if (lines.isEmpty) return lines;

    if (translation != null && translation.trim().isNotEmpty) {
      lines = attachTranslation(lines, translation);
    }
    if (romanization != null && romanization.trim().isNotEmpty) {
      lines = attachSecondary(lines, romanization, (line, text) {
        return line.withRomanization(text);
      });
    }
    return lines;
  }

  /// 只解析主歌词（忽略翻译）。
  static List<LyricLine> parseLines(String raw) {
    if (raw.trim().isEmpty) return const [];
    final lines = <LyricLine>[];
    final timeTag = RegExp(r'\[(\d+):(\d+)(?:[.:](\d+))?\]');

    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trimRight();
      if (line.isEmpty) continue;
      final matches = timeTag.allMatches(line);
      if (matches.isEmpty) continue; // 元信息或纯文本行

      final body = line.replaceAll(timeTag, '');
      final words = _parseWords(body);
      // 有逐字片段时 text 由片段拼接，否则剥掉标签取纯文本。两条路径的
      // 结果必须一致，否则折行预算（按 text）与实际绘制（按 words）会错位。
      final text = words.isEmpty
          ? body.replaceAll(_wordTag, '').trim()
          : words.map((w) => w.text).join();

      for (final m in matches) {
        lines.add(LyricLine(_timeOf(m), text, words: words));
      }
    }
    lines.sort((a, b) => a.time.compareTo(b.time));
    return lines;
  }

  /// 逐字标签 `<mm:ss.xxx>`。时间是**绝对时间**（相对歌曲起点），
  /// 不是相对行首的偏移——网易云 YRC、酷狗 KRC 转换后都是这个形态。
  static final RegExp _wordTag = RegExp(r'<(\d+):(\d+)(?:[.:](\d+))?>');

  /// 从行内文本中抽出逐字片段。
  ///
  /// 每个 `<t>` 之后到下一个 `<t>` 之前的内容属于该字。少于两个标签时视为
  /// 没有逐字信息：只有一个标签通常是「整句一个时间戳」的等价写法，
  /// 当成逐字反而会让整行在第一个字时全亮。
  ///
  /// **时长取到下一个字起点的距离**：增强 LRC 的字标签只带起始时间，但扫光
  /// 羽化要按「字宽 + 时长」自适应（慢字窄、快字宽）。不给时长的话羽化只能
  /// 落固定基线，长音和短音的过渡带一样宽，观感会糊。最后一个字没有下一个
  /// 字可参照，保持 [Duration.zero]，由渲染层退化为保守值。
  static List<LyricWord> _parseWords(String body) {
    final matches = _wordTag.allMatches(body).toList();
    if (matches.length < 2) return const [];
    final words = <LyricWord>[];
    for (var i = 0; i < matches.length; i++) {
      final m = matches[i];
      final end = i + 1 < matches.length ? matches[i + 1].start : body.length;
      final text = body.substring(m.end, end);
      if (text.isEmpty) continue;
      final time = _timeOf(m);
      final next = i + 1 < matches.length ? _timeOf(matches[i + 1]) : null;
      final gap = next == null ? Duration.zero : next - time;
      words.add(
        LyricWord(
          time,
          text,
          duration: gap > Duration.zero ? gap : Duration.zero,
        ),
      );
    }
    return words;
  }

  static Duration _timeOf(RegExpMatch m) {
    final min = int.tryParse(m.group(1) ?? '0') ?? 0;
    final sec = int.tryParse(m.group(2) ?? '0') ?? 0;
    final fracRaw = m.group(3) ?? '0';
    // 处理 1~3 位小数
    final millis = int.tryParse(fracRaw.padRight(3, '0').substring(0, 3)) ?? 0;
    return Duration(minutes: min, seconds: sec, milliseconds: millis);
  }

  /// 把翻译按时间戳对齐到主歌词行。
  ///
  /// 采用双指针近似匹配：翻译行时间与主歌词行相差在 [tolerance] 内即视为同一句。
  /// 对不上的主歌词行保持无翻译（与 MusicFree 置空的做法一致，只是容差更宽）。
  static List<LyricLine> attachTranslation(
    List<LyricLine> lines,
    String translation, {
    Duration tolerance = const Duration(milliseconds: 300),
  }) {
    return attachSecondary(
      lines,
      translation,
      (line, text) => line.withTranslation(text),
      tolerance: tolerance,
    );
  }

  /// 把「副歌词」（翻译 / 音译）按时间戳对齐到主歌词行。
  ///
  /// 两者对齐规则完全相同，只是落到不同字段，所以共用这段双指针逻辑。
  static List<LyricLine> attachSecondary(
    List<LyricLine> lines,
    String secondary,
    LyricLine Function(LyricLine line, String text) attach, {
    Duration tolerance = const Duration(milliseconds: 300),
  }) {
    final secLines = parseLines(secondary);
    if (secLines.isEmpty) return lines;

    final merged = <LyricLine>[];
    var p2 = 0;
    for (final line in lines) {
      // 跳过明显早于当前主歌词行的副歌词行。
      while (p2 < secLines.length - 1 &&
          secLines[p2].time + tolerance < line.time) {
        p2++;
      }
      final diff = secLines[p2].time - line.time;
      final abs = diff.isNegative ? -diff : diff;
      final text = secLines[p2].text;
      merged.add(
        abs <= tolerance && text.isNotEmpty ? attach(line, text) : line,
      );
    }
    return merged;
  }

  /// 给定播放位置，返回当前应高亮的行索引（无歌词返回 -1）。
  ///
  /// [offset] 是用户设置的歌词偏移（正数 = 歌词延后出现）。它只改变**查找
  /// 位置**，不改动解析出的时间戳：解析结果保持原样，偏移归零后立即回到
  /// 原始对齐，不需要重新解析。
  ///
  /// 注意方向：偏移为正（歌词延后）时要往前找，即用 `position - offset`
  /// 去比时间戳。若写成 `position + offset`，用户调「+0.5 秒」会看到歌词
  /// 更早出现，与文案相反。
  static int activeIndex(
    List<LyricLine> lines,
    Duration position, {
    Duration offset = Duration.zero,
  }) {
    if (lines.isEmpty) return -1;
    final target = position - offset;
    for (var i = lines.length - 1; i >= 0; i--) {
      if (target >= lines[i].time) return i;
    }
    return 0;
  }
}
