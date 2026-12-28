/// 曲目匹配：把不同来源的曲目归一成「可能是同一首歌」。
///
/// 纯函数，不依赖数据库、不依赖 Riverpod、不依赖播放器。入库流程调用它，
/// 单测可以直接覆盖各种脏数据。
///
/// 为什么需要单独的匹配层：插件是「一体机」，元数据和播放源不分离，
/// 同一首歌从酷狗和 QQ 音乐进来时 id 不同、sourceKey 不同，宿主只能靠
/// 标题/歌手/时长推断。Spotube 靠外部元数据 id 天然同一，没有这层问题。
library;

/// 归一化后的匹配键。入库时算好写进 `track_search_keys`，
/// 索引查询靠它把候选集从全库裁到个位数。
class MatchKeys {
  const MatchKeys({
    required this.titleKey,
    required this.artistKey,
    required this.titleFirstChar,
    required this.versionTag,
  });

  /// 归一化标题：小写、去空白、去括号内容、必要时去掉「 - 歌手」后缀。
  final String titleKey;

  /// 归一化歌手：多歌手按 [_kArtistSeparator] 拼接，顺序保留。
  final String artistKey;

  /// 标题首字，用于「标题对不上时按首字 + 时长区间」的兜底索引。
  final String titleFirstChar;

  /// 版本标记：`live` / `remaster` / `remix` / `acoustic` / `instrumental` /
  /// `demo` / `cover` / `deluxe`；无标记为空串。
  final String versionTag;

  @override
  bool operator ==(Object other) =>
      other is MatchKeys &&
      other.titleKey == titleKey &&
      other.artistKey == artistKey &&
      other.versionTag == versionTag;

  @override
  int get hashCode => Object.hash(titleKey, artistKey, versionTag);

  @override
  String toString() =>
      'MatchKeys(title=$titleKey, artist=$artistKey, version=$versionTag)';
}

/// 匹配结果。
enum MatchKind {
  /// 精确命中：(sourceKey, id) 或 (pluginId, id) 相同。入库流程在调本类之前
  /// 用 SQL 完成，这里只用于描述合并原因。
  exact,

  /// 规则合并：标题、歌手、版本全部一致，时长不冲突。
  rule,

  /// 打分合并：达到 [kAutoMergeThreshold]。
  scored,

  /// 新建：没有命中任何一条已有曲目。
  created,
}

/// 一条匹配结论。
class MatchResult {
  const MatchResult({
    required this.kind,
    required this.score,
    this.vetoed = false,
    this.reason = '',
  });

  final MatchKind kind;

  /// 打分结果；规则合并与精确命中不需要打分，记 1.0。
  final double score;

  /// 版本差异等硬条件否决时为 true——此时 [score] 无意义，调用方应直接新建。
  final bool vetoed;

  /// 可读原因，写进日志与 `match_kind`/`match_score`，便于回溯误合并。
  final String reason;

  bool get canMerge => !vetoed && kind != MatchKind.created;

  @override
  String toString() =>
      'MatchResult(${kind.name}, score=${score.toStringAsFixed(2)}, '
      'vetoed=$vetoed${reason.isEmpty ? '' : ', $reason'})';
}

// ---- 阈值 ----

/// 自动合并阈值。高于 Spotube 的 `confidentMatch = 0.6`：那边用于「从搜索
/// 结果里挑候选」，挑错用户换一个源即可；这里用于「合并实体」，错了不可逆。
const double kAutoMergeThreshold = 0.9;

/// 疑似区间下界：达到此值但不达 [kAutoMergeThreshold] 时只记录疑似，
/// 不自动合并。
const double kSuspectedThreshold = 0.6;

/// 规则合并允许的时长差上限。项目里插件经常不给时长（见
/// `playback_store.dart` 对酷狗的说明），所以「任一方缺失」不否决，
/// 只有两边都有值且差得太远才否决。
const Duration kRuleDurationTolerance = Duration(seconds: 5);

/// 打分里「时长差可给满分」的阈值。
const Duration kScoreDurationExact = Duration(seconds: 10);

/// 打分里「时长差可给半分」的阈值。
const Duration kScoreDurationLoose = Duration(seconds: 30);

const String _kArtistSeparator = '\u001F';

// ---- 归一化 ----

/// 版本关键词表。中英双语都收，因为插件返回的标题格式不统一。
///
/// 顺序有意义：先匹配更长的词（`remastered` 在 `remaster` 之前），
/// 避免短词先命中导致归一结果不一致。
const Map<String, List<String>> _kVersionWords = {
  'live': ['live', '现场', '演唱會', '演唱会'],
  'remaster': ['remastered', 'remaster', '重制', '重新混音'],
  'remix': ['remix', '混音', 'dj版'],
  'acoustic': ['acoustic', 'unplugged', '不插电'],
  'instrumental': ['instrumental', 'karaoke', '伴奏', '纯音乐'],
  'demo': ['demo', '小样'],
  'cover': ['cover', '翻唱'],
  'deluxe': ['deluxe', '豪华版', '豪華版'],
};

/// 生成归一化匹配键。
///
/// 注意顺序：**版本词必须在去括号之前提取**，否则 `晴天 (Live)` 的 `live`
/// 会随括号内容一起被丢掉，导致它和原版被判为同一首。
MatchKeys computeMatchKeys({
  required String title,
  required List<String> artists,
}) {
  final normalizedTitle = title.toLowerCase();
  final versionTag = _extractVersionTag(normalizedTitle);
  final stripped = _stripVersionWords(normalizedTitle);
  final core = _titleCore(stripped, artists);
  final key = _collapse(core);
  return MatchKeys(
    titleKey: key,
    artistKey: _artistKey(artists),
    titleFirstChar: key.isEmpty ? '' : key.substring(0, 1),
    versionTag: versionTag,
  );
}

/// 去掉括号内容后的标题核心。
///
/// ` - ` 后缀只在**后缀与某个歌手名高度匹配**时才剥，避免误伤
/// 「前奏 - 尾奏」这类标题本身带短横线的歌。
String _titleCore(String title, List<String> artists) {
  var s = _stripBrackets(title);
  s = _stripArtistSuffix(s, artists);
  return s.trim();
}

String _stripBrackets(String value) {
  // 中英文括号、方括号、书名号都算「附属信息」。
  final re = RegExp(r'[（(【\[{<][^）)】\]}>]{0,60}[）)】\]}>]');
  return value.replaceAll(re, ' ');
}

String _stripArtistSuffix(String value, List<String> artists) {
  final separators = [' - ', ' – ', ' — ', '｜', '|'];
  for (final sep in separators) {
    final index = value.indexOf(sep);
    if (index <= 0) continue;
    final head = value.substring(0, index).trim();
    final tail = value.substring(index + sep.length).trim();
    if (head.isEmpty || tail.isEmpty) continue;
    final tailKey = _collapse(tail);
    if (tailKey.isEmpty) continue;
    // 只有后缀与某个歌手匹配时才认为是「歌手拼进了标题」。
    for (final artist in artists) {
      final artistKey = _collapse(artist.toLowerCase());
      if (artistKey.isEmpty) continue;
      if (tailKey == artistKey ||
          tailKey.startsWith(artistKey) ||
          artistKey.startsWith(tailKey)) {
        return head;
      }
    }
  }
  return value;
}

String _extractVersionTag(String title) {
  for (final entry in _kVersionWords.entries) {
    for (final word in entry.value) {
      if (title.contains(word)) return entry.key;
    }
  }
  return '';
}

String _stripVersionWords(String title) {
  var s = title;
  for (final words in _kVersionWords.values) {
    for (final word in words) {
      s = s.replaceAll(word, ' ');
    }
  }
  return s;
}

String _collapse(String value) {
  var s = _toHalfWidth(value);
  s = s.replaceAll(RegExp(r'[\s　]+'), '');
  // 保留字母、数字、常见标点以外的符号会干扰比较，统一去掉。
  s = s.replaceAll(RegExp(r"""[·・\.\,\!\?\;\"'`~@#\$%\^&\*\+\-=_\\/]"""), '');
  return s;
}

/// 全角字符转半角（全角字母数字与常见标点）。
String _toHalfWidth(String input) {
  final buffer = StringBuffer();
  for (final rune in input.runes) {
    if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buffer.writeCharCode(rune - 0xFEE0);
    } else if (rune == 0x3000) {
      buffer.write(' ');
    } else {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

String _artistKey(List<String> artists) {
  final keys = <String>[];
  for (final artist in artists) {
    final key = _collapse(artist.toLowerCase());
    if (key.isNotEmpty) keys.add(key);
  }
  return keys.join(_kArtistSeparator);
}

// ---- 匹配判定 ----

/// 两个曲目是否应合并。调用方按顺序使用：
///
/// 1. 先用 (sourceKey, id) 或 (pluginId, id) 做精确查库，命中即结束；
/// 2. 未命中再调本函数，对候选集逐条判定，取第一个 [MatchResult.canMerge]。
///
/// 返回结果的 [MatchResult.kind]：
/// - [MatchKind.rule]：规则合并（最强信号，不受分数限制）；
/// - [MatchKind.scored]：分数达到 [kAutoMergeThreshold]；
/// - [MatchKind.created]：不合并。
///
/// [MatchResult.vetoed] 为 true 时表示硬否决（版本不同），此时即使分数很高
/// 也不能合并。
MatchResult matchTracks({
  required MatchKeys newKeys,
  required List<String> newArtists,
  required Duration? newDuration,
  required String newTitle,
  required MatchKeys candidateKeys,
  required List<String> candidateArtists,
  required Duration? candidateDuration,
  required String candidateTitle,
}) {
  final veto = _versionVeto(newKeys, candidateKeys);
  if (veto != null) {
    return MatchResult(
      kind: MatchKind.created,
      score: 0,
      vetoed: true,
      reason: veto,
    );
  }

  final ruleReason = _ruleMatch(
    newKeys: newKeys,
    newArtists: newArtists,
    newDuration: newDuration,
    candidateKeys: candidateKeys,
    candidateArtists: candidateArtists,
    candidateDuration: candidateDuration,
  );
  if (ruleReason != null) {
    return MatchResult(kind: MatchKind.rule, score: 1.0, reason: ruleReason);
  }

  final scored = scoreTracks(
    newKeys: newKeys,
    newDuration: newDuration,
    newTitle: newTitle,
    candidateKeys: candidateKeys,
    candidateDuration: candidateDuration,
    candidateTitle: candidateTitle,
  );
  if (scored >= kAutoMergeThreshold) {
    return MatchResult(
      kind: MatchKind.scored,
      score: scored,
      reason: '打分 ${scored.toStringAsFixed(2)} 达到自动合并阈值',
    );
  }
  if (scored >= kSuspectedThreshold) {
    return MatchResult(
      kind: MatchKind.created,
      score: scored,
      reason: '打分 ${scored.toStringAsFixed(2)} 落在疑似区间，不自动合并',
    );
  }
  return MatchResult(
    kind: MatchKind.created,
    score: scored,
    reason:
        '打分 ${scored.toStringAsFixed(2)} 低于 ${kSuspectedThreshold.toStringAsFixed(1)}',
  );
}

/// 版本差异是硬否决条件，不是扣分项。
///
/// `晴天` 与 `晴天 (Live)` 的归一化标题相同、歌手相同、时长接近，按打分
/// 会得到高分——但它们是不同的录音，合并会让用户切源时听到完全不同的版本。
String? _versionVeto(MatchKeys a, MatchKeys b) {
  if (a.versionTag == b.versionTag) return null;
  return '版本标记不同（${a.versionTag.isEmpty ? '原版' : a.versionTag} vs '
      '${b.versionTag.isEmpty ? '原版' : b.versionTag}）';
}

String? _ruleMatch({
  required MatchKeys newKeys,
  required List<String> newArtists,
  required Duration? newDuration,
  required MatchKeys candidateKeys,
  required List<String> candidateArtists,
  required Duration? candidateDuration,
}) {
  if (newKeys.titleKey.isEmpty) return null;
  if (newKeys.titleKey != candidateKeys.titleKey) return null;
  if (!_sameArtistSet(newArtists, candidateArtists)) return null;
  // 两边都有时长时要求足够接近；任一方缺失则不否决（插件经常不给时长）。
  if (newDuration != null && candidateDuration != null) {
    final diff = (newDuration - candidateDuration).abs();
    if (diff > kRuleDurationTolerance) {
      return null;
    }
  }
  return '标题+歌手完全一致，版本一致';
}

/// 歌手集合比较：忽略顺序与大小写，允许「周杰伦」与「周杰伦/Jay Chou」
/// 这类单边包含的情况。
bool _sameArtistSet(List<String> a, List<String> b) {
  final ka = a
      .map((e) => _collapse(e.toLowerCase()))
      .where((e) => e.isNotEmpty);
  final kb = b
      .map((e) => _collapse(e.toLowerCase()))
      .where((e) => e.isNotEmpty);
  final setB = kb.toSet();
  if (setB.isEmpty) return ka.isEmpty;
  for (final key in ka) {
    if (setB.contains(key)) return true;
    for (final other in setB) {
      if (key.contains(other) || other.contains(key)) return true;
    }
  }
  return false;
}

/// 打分（0~1）。只在规则合并未命中时使用。
///
/// 权重参考 Spotube 的 `RealNewPipeAudioAPI.transformVideo`：
/// 标题 0.3 / 歌手 0.3 / 时长 0.2 或 0.1 / 歌手在标题 0.1 / 专辑在标题 0.1。
double scoreTracks({
  required MatchKeys newKeys,
  required Duration? newDuration,
  required String newTitle,
  required MatchKeys candidateKeys,
  required Duration? candidateDuration,
  required String candidateTitle,
}) {
  var score = 0.0;

  final newTitleKey = newKeys.titleKey;
  final candidateTitleKey = candidateKeys.titleKey;
  if (newTitleKey.isNotEmpty && candidateTitleKey.isNotEmpty) {
    final a = _collapse(newTitle);
    final b = _collapse(candidateTitle);
    if (a.isNotEmpty && b.isNotEmpty) {
      if (a == b || a.contains(b) || b.contains(a)) {
        score += 0.3;
      } else {
        // 词级比较：标题所有词都在候选标题里
        final tokens = a.split('').toSet();
        if (tokens.isNotEmpty && _tokenSubset(a, b)) score += 0.2;
      }
    }
  }

  if (newKeys.artistKey.isNotEmpty &&
      newKeys.artistKey == candidateKeys.artistKey) {
    score += 0.3;
  } else if (newKeys.artistKey.isNotEmpty &&
      candidateKeys.artistKey.isNotEmpty) {
    final a = newKeys.artistKey.split(_kArtistSeparator);
    final b = candidateKeys.artistKey.split(_kArtistSeparator);
    if (_sameArtistSet(a, b)) score += 0.2;
  }

  if (newDuration != null && candidateDuration != null) {
    final diff = (newDuration - candidateDuration).abs();
    if (diff <= kScoreDurationExact) {
      score += 0.2;
    } else if (diff <= kScoreDurationLoose) {
      score += 0.1;
    }
  }

  final artistInTitle =
      newKeys.artistKey.isNotEmpty &&
      _artistAppearsInTitle(newKeys.artistKey, candidateTitleKey);
  if (artistInTitle) score += 0.1;

  if (newKeys.titleKey.contains(candidateKeys.artistKey) &&
      candidateKeys.artistKey.isNotEmpty) {
    score += 0.05;
  }

  return score > 1.0 ? 1.0 : score;
}

/// [a] 的所有字符都出现在 [b] 中（标题词集包含）。
bool _tokenSubset(String a, String b) {
  final set = b.split('').toSet();
  for (final ch in a.split('')) {
    if (ch.trim().isEmpty) continue;
    if (!set.contains(ch)) return false;
  }
  return true;
}

bool _artistAppearsInTitle(String artistKey, String titleKey) {
  if (artistKey.isEmpty || titleKey.isEmpty) return false;
  for (final artist in artistKey.split(_kArtistSeparator)) {
    if (artist.isEmpty) continue;
    if (titleKey.contains(artist)) return true;
  }
  return false;
}
