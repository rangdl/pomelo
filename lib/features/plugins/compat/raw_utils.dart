/// 插件原始数据的读取工具。
///
/// 这里只做「从插件字段取值」的脏活，属于兼容层内部实现，禁止被兼容层之外
/// 的代码引用。宿主模型与 UI 只消费归一后的强类型数据。
library;

/// 把任意 Map 统一成字符串键的可变 Map。
Map<String, dynamic> asStringMap(Map raw) {
  return <String, dynamic>{
    for (final entry in raw.entries) '${entry.key}': entry.value,
  };
}

/// 取第一个非空字符串字段。
///
/// 插件常把缺失字段写成字面量 "null"/"undefined"，一并视为空。
String firstText(Map raw, List<String> keys, [String fallback = '']) {
  for (final key in keys) {
    final text = textOf(raw[key]);
    if (text.isNotEmpty) return text;
  }
  return fallback;
}

/// 单个值转成去空白字符串；null / "null" / "undefined" 视为空。
String textOf(dynamic value) {
  if (value == null) return '';
  final text = '$value'.trim();
  if (text == 'null' || text == 'undefined') return '';
  return text;
}

/// 取第一个可用的封面字段并去掉搜索高亮标签。
String firstArtwork(Map raw) {
  final url = firstText(raw, const [
    'artwork',
    'cover',
    'coverImgUrl',
    'picUrl',
    'img',
    'avatar',
    'icon',
  ]);
  return stripMarkup(url);
}

/// 去掉搜索结果里的高亮标签（`<em>`、`<b>` 等）与常见 HTML 实体。
///
/// 各平台搜索接口会把命中的关键词包一层标签返回，例如酷狗的
/// `<em>晴天</em>`。不清理会原样显示成歌名/歌手/专辑的一部分。
String stripMarkup(String value) {
  if (value.isEmpty || (!value.contains('<') && !value.contains('&'))) {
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

/// 整数取值；解析失败返回 null。
int? intOf(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.round();
  final text = textOf(value);
  if (text.isEmpty) return null;
  return num.tryParse(text)?.round();
}

/// 毫秒 / 秒时间戳统一成 DateTime。
///
/// 用 `1e11` 作分界：1e11 毫秒 ≈ 1973 年，1e11 秒 ≈ 5138 年，
/// 不会把两种单位判反。非正数返回 null。
DateTime? dateFromEpoch(dynamic value) {
  final number = value is num ? value : num.tryParse(textOf(value));
  if (number == null || number <= 0) return null;
  final millis = number < 1e11 ? (number * 1000).round() : number.round();
  return DateTime.fromMillisecondsSinceEpoch(millis);
}

/// 时长归一：插件可能给秒、毫秒，或 "03:20" 这类字符串。
Duration? durationOf(dynamic value) {
  if (value == null) return null;
  if (value is String) {
    final text = value.trim();
    if (text.isEmpty) return null;
    final parts = text.split(':');
    if (parts.length == 2 || parts.length == 3) {
      final numbers = parts.map((e) => int.tryParse(e.trim())).toList();
      if (numbers.every((e) => e != null)) {
        var seconds = 0;
        for (final n in numbers) {
          seconds = seconds * 60 + n!;
        }
        return seconds <= 0 ? null : Duration(seconds: seconds);
      }
    }
    final parsed = num.tryParse(text);
    if (parsed == null) return null;
    value = parsed;
  }
  if (value is! num || value <= 0) return null;
  // 大于 10000 的数值按毫秒处理：歌曲秒数几乎不会超过 10000 秒，
  // 而毫秒数几乎都会超过 10000。
  return value > 10000
      ? Duration(milliseconds: value.round())
      : Duration(seconds: value.round());
}

/// 读取歌手列表。
///
/// `artists` 为数组时逐项取名字；否则回退到 `artist` / `singer` 字符串，
/// 作为一项保存，不按符号拆分，避免误伤名字本身带符号的歌手。
List<String> artistsOf(Map raw) {
  final list = <String>[];
  final artists = raw['artists'];
  if (artists is List) {
    for (final item in artists) {
      final name = item is Map
          ? firstText(item, const ['name', 'artist', 'title', 'nickname'])
          : textOf(item);
      final cleaned = stripMarkup(name);
      if (cleaned.isNotEmpty) list.add(cleaned);
    }
  }
  if (list.isNotEmpty) return list;
  final single = stripMarkup(
    firstText(raw, const ['artist', 'singer', 'artistName']),
  );
  return single.isEmpty ? const <String>[] : <String>[single];
}
