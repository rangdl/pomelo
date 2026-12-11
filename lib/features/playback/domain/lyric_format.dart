/// 逐字歌词的原始格式。
///
/// 不同平台的逐字歌词格式完全不同，插件负责**解密并原样透传**，
/// 由宿主按这里声明的格式解析——不让插件改写格式。
///
/// 之所以不在插件里转换：转换是有损的（第一版把 KRC 的逐字时长丢了，
/// 导致「字已唱完、光带还在扫」），而且每接一个音源就要再写一遍转换。
library;

enum LyricFormat {
  /// 增强 LRC：`[mm:ss.xx]<mm:ss.xx>字`，字标签是**绝对时间**。
  ///
  /// 通用格式，手写歌词、老插件、其它音源都用它。
  enhancedLrc,

  /// 酷狗 KRC：`[start_ms,dur_ms]<offset,dur,prop>字`。
  ///
  /// 字标签的 offset 是**相对行首的偏移**，必须加上行首时间。
  krc,

  /// 网易云 YRC：`[start_ms,dur_ms](start,dur,prop)字`。
  ///
  /// 字标签的时间是**绝对时间**，与 KRC 不同。
  yrc,
}

/// 从歌词文本自动探测逐字格式。
///
/// 依据是每行的**字标签语法**，不是行首时间戳——KRC 与 YRC 的行首
/// 都是 `[start,dur]`，只有字标签能区分：
///
/// ```
/// KRC : [12500,4200]<0,300,0>運
/// YRC : [12500,4200](12500,300,0)運
/// LRC : [00:12.500]<00:12.500>運
/// ```
///
/// 探测不到（纯行级歌词、空文本）时返回 [LyricFormat.enhancedLrc]：
/// 它是唯一一种「标签可选、只有行首也能解析」的格式，作为兜底不会出错。
LyricFormat detectLyricFormat(String raw) {
  // 只看前若干行：格式在整首歌里是统一的，扫全量没必要。
  // 元数据行（[ti:] / [ar:] / [language:] 等）先跳过。
  var scanned = 0;
  for (final rawLine in raw.split('\n')) {
    if (scanned >= 12) break;
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (_isMetadataLine(line)) continue;
    scanned++;

    // 行首是 `[数字,数字]` → KRC / YRC，再看字标签是 <> 还是 ()。
    if (_numericLineTag.hasMatch(line)) {
      if (_yrcWordTag.hasMatch(line)) return LyricFormat.yrc;
      if (_krcWordTag.hasMatch(line)) return LyricFormat.krc;
      // 有行首数字标签但没有字标签：行级歌词，按增强 LRC 兜底。
      return LyricFormat.enhancedLrc;
    }

    // `[mm:ss.xx]` 行首 → 增强 LRC（或普通 LRC，解析器内部再分支）。
    if (_lrcLineTag.hasMatch(line)) return LyricFormat.enhancedLrc;
  }
  return LyricFormat.enhancedLrc;
}

/// 行首元数据：`[ti:` / `[ar:` / `[language:` 等字母开头的标签。
final RegExp _isMetadataPattern = RegExp(r'^\[[A-Za-z][A-Za-z0-9_]*:');

bool _isMetadataLine(String line) => _isMetadataPattern.hasMatch(line);

/// KRC / YRC 的行首时间戳：`[start_ms,duration_ms]`。
final RegExp _numericLineTag = RegExp(r'^\[\d+,\d+\]');

/// LRC 的行首时间戳：`[mm:ss.xx]` 或 `[mm:ss.xxx]`。
final RegExp _lrcLineTag = RegExp(r'^\[\d{1,3}:\d{1,2}[.:]\d{1,3}\]');

/// KRC 字标签：`<offset,duration[,prop]>`。
final RegExp _krcWordTag = RegExp(r'<-?\d+,-?\d+(?:,-?\d+)?>');

/// YRC 字标签：`(start,duration[,prop])`。
final RegExp _yrcWordTag = RegExp(r'\(-?\d+,-?\d+(?:,-?\d+)?\)');
