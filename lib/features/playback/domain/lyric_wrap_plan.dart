import 'dart:math' as math;

/// 歌词折行规划：把一行过长的歌词拆成若干视觉行。
///
/// 抽成纯逻辑便于单测——真正的排版依赖 `TextPainter` 与字体度量，在
/// widget 测试里很难断言「第几个字换行」这种细节。
///
/// **为什么需要**：原实现 `maxLines: 1` + `ellipsis`，中文长句（尤其
/// 说唱、古风、以及带翻译的双语歌词）会被硬截断成「…」，用户看不到
/// 完整歌词。
///
/// **按字符而非按像素切分**：`TextPainter` 能量出精确宽度，但它需要
/// `TextStyle`、`textScaler`、`locale` 全部就位，且每帧都要重算。歌词
/// 文本以中日韩为主，等宽性极好，用「每行最多 N 个视觉单位」近似即可，
/// 渲染层再用 `TextPainter` 校验一次是否真的放得下。
///
/// **视觉宽度**：中日韩全角字符算 2，拉丁字母/数字/标点算 1。这样
/// 「中英混排」的歌词折行位置才合理——按字符数算会让中文行明显过宽。
abstract final class LyricWrapPlan {
  /// 单个视觉行的最大宽度（以「半角单位」计）。
  ///
  /// 取值依据：播放页歌词区在 compact 宽度（约 360dp）下，20sp 字号的
  /// 中文一行大约能放 13–14 个字，即 26–28 个半角单位。取 26 留一点余量，
  /// 避免刚好卡在边界上导致末字被挤到下一行。
  static const int maxUnitsPerRow = 26;

  /// 把 [text] 按视觉宽度拆成若干行。
  ///
  /// 切分优先级（尽量不在词语中间断开）：
  /// 1. 空格（中英混排、拉丁文）；
  /// 2. 中日韩标点（，。！？、；：）——标点应留在上一行末尾；
  /// 3. 任意位置（中文没有词边界，只能硬切）。
  ///
  /// 返回空列表表示无内容（调用方按「纯音乐」占位处理）。
  static List<String> wrap(String text, {int maxUnits = maxUnitsPerRow}) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return const [];
    if (maxUnits <= 0) return [trimmed];

    final rows = <String>[];
    var start = 0;
    var units = 0;

    for (var i = 0; i < trimmed.length; i++) {
      final w = _visualWidth(trimmed.codeUnitAt(i));
      final ch = trimmed[i];
      // 加上当前字符会超宽：在这里断开。
      //
      // 例外：当前字符是**闭合标点**（，。！？等）时允许悬挂在行尾——
      // 中文排版里标点出现在下一行开头比轻微超宽难看得多。这是「避头尾」
      // 规则的简化版，只处理行首不能出现的标点，不处理行尾禁则。
      final hangs = _isCjkPunctuation(ch) && units > 0;
      if (units + w > maxUnits && i > start && !hangs) {
        // 优先在最近的空格/标点处断，避免把词切开。
        final cut = _preferredBreak(trimmed, start, i);
        rows.add(trimmed.substring(start, cut).trimRight());
        start = cut;
        units = 0;
        // 从断点重新累计到当前位置。
        for (var j = start; j <= i; j++) {
          units += _visualWidth(trimmed.codeUnitAt(j));
        }
        continue;
      }
      units += w;
    }

    if (start < trimmed.length) {
      final tail = trimmed.substring(start).trim();
      if (tail.isNotEmpty) rows.add(tail);
    }
    return rows;
  }

  /// 在 `[start, end)` 里找最适合断行的位置，返回断点索引。
  ///
  /// 从 [end] 往前找，找到空格或中日韩标点就断在它**之后**（标点留在
  /// 上一行）；找不到就用 [end] 硬切。
  ///
  /// **不设「只搜后半段」的下限**：那样会把位于行首附近的唯一断点漏掉，
  /// 例如「hello world again」在 maxUnits=11 时，空格恰好落在搜索窗口
  /// 之外，结果被硬切成 `hello` / ` world again`。宁可切出短一点的行，
  /// 也不要在单词中间断开。只有「整行只剩一个字符」时才放弃查找，
  /// 否则 `floor = start + 1` 会让 `i > floor` 一次都不执行。
  static int _preferredBreak(String text, int start, int end) {
    for (var i = end; i > start + 1; i--) {
      final ch = text[i - 1];
      if (ch == ' ' || _isCjkPunctuation(ch)) return i;
    }
    return end;
  }

  /// 是否中日韩标点（这些标点后断行不会造成阅读障碍）。
  static bool _isCjkPunctuation(String ch) {
    const marks = '，。！？；：、）》」』】';
    return marks.contains(ch);
  }

  /// 单个字符的视觉宽度（半角 = 1，全角 = 2）。
  static int _visualWidth(int codeUnit) {
    // 中日韩统一表意文字、全角标点、假名、韩文音节。
    if (codeUnit >= 0x1100 && codeUnit <= 0x115F) return 2; // 韩文字母
    if (codeUnit >= 0x2E80 && codeUnit <= 0xA4CF) return 2; // CJK 部首…彝文
    if (codeUnit >= 0xAC00 && codeUnit <= 0xD7A3) return 2; // 韩文音节
    if (codeUnit >= 0xF900 && codeUnit <= 0xFAFF) return 2; // CJK 兼容
    if (codeUnit >= 0xFE30 && codeUnit <= 0xFE6F) return 2; // CJK 兼容形式
    if (codeUnit >= 0xFF00 && codeUnit <= 0xFF60) return 2; // 全角形式
    if (codeUnit >= 0xFFE0 && codeUnit <= 0xFFE6) return 2; // 全角符号
    return 1;
  }

  /// 估算折行后的行数（渲染层用它算行高）。
  ///
  /// 与 [wrap] 保持同一套宽度规则，避免「算行数」与「真折行」结果不一致。
  static int rowCount(String text, {int maxUnits = maxUnitsPerRow}) {
    return math.max(1, wrap(text, maxUnits: maxUnits).length);
  }
}

/// 折行后每一行的几何信息：用于滚动定位。
///
/// 原来列表用固定 `itemExtent`，滚动目标直接算 `active * 行高`。折行之后
/// 每行高度不同，必须改为「累加前缀高度」，否则当前行会滚不到视口中间，
/// 越往后偏得越多。
///
/// 抽成独立类是为了能单测这套累加逻辑——真正的渲染依赖字体度量，
/// 断言不了「滚到第几像素」，但可以断言「第 i 行的顶边 = 前 i 行高度之和」。
class LyricRowGeometry {
  /// [rowCounts] 是每一逻辑行的折行数（由 [LyricWrapPlan.wrap] 得到）。
  ///
  /// [lineHeight] 是**单个视觉行**的高度；[extraSpacing] 是每逻辑行额外
  /// 的上下留白（歌词行之间需要一点呼吸感）。
  LyricRowGeometry({
    required List<int> rowCounts,
    required this.lineHeight,
    this.extraSpacing = 0,
  }) : _heights = [
         for (final n in rowCounts) n * lineHeight + (n > 1 ? extraSpacing : 0),
       ] {
    var sum = 0.0;
    for (final h in _heights) {
      _offsets.add(sum);
      sum += h;
    }
    _total = sum;
  }

  final double lineHeight;
  final double extraSpacing;

  final List<double> _heights;
  final List<double> _offsets = [];
  double _total = 0;

  /// 逻辑行数。
  int get length => _heights.length;

  /// 全部逻辑行的总高度。
  double get totalHeight => _total;

  /// 第 [index] 逻辑行的行高。
  double heightAt(int index) =>
      index >= 0 && index < _heights.length ? _heights[index] : 0;

  /// 第 [index] 逻辑行的顶边（相对内容起点）。
  double offsetAt(int index) =>
      index >= 0 && index < _offsets.length ? _offsets[index] : 0;

  /// 让第 [index] 行居中所需的滚动偏移。
  ///
  /// 返回的是**列表滚动位置**（已含顶部留白），调用方只需再按
  /// `maxScrollExtent` 夹一次。
  ///
  /// 推导：第 i 行的顶边在内容坐标里是 `paddingTop + offsetAt(i)`，
  /// 其中心是 `paddingTop + offsetAt(i) + height/2`；要让它落在视口中心
  /// `viewportHeight / 2`，滚动量就是两者之差。
  ///
  /// 显式传入 [paddingTop] 而不是假设它等于半个视口：列表留白取的是
  /// `(视口高 - 单行高)/2`，与 `视口高/2` 差半个行高，靠巧合推导会在
  /// 改动留白后静默错位。
  double centerOffsetFor(
    int index, {
    required double viewportHeight,
    required double paddingTop,
  }) {
    if (index < 0 || index >= _heights.length) return 0;
    final center = paddingTop + offsetAt(index) + _heights[index] / 2;
    return center - viewportHeight / 2;
  }
}
