import 'lyric_doc.dart';

/// 一个可选的歌词版本（「选择歌词」弹窗里的条目）。
/// 由插件的 `search({ type: 'lyric' })` 产出，用户选中后原样回传给
/// `getLyric({ candidate })`。宿主**不解读** [extra]：那是插件私域数据
/// （酷狗用 `{accesskey}` 定位版本），改了格式只会让插件取不到词。
///
/// 之所以单独建模型而不是复用 `Track`：候选不是可播放曲目，没有音源、
/// 封面、专辑这些概念，硬塞进 `Track` 会让播放层误以为它能播放。
class LyricCandidate {
  const LyricCandidate({
    required this.id,
    required this.pluginId,
    this.title,
    this.artists = const <String>[],
    this.duration,
    this.score,
    this.tags = const <String>[],
    this.extra = const <String, Object?>{},
    this.embedded,
  });

  /// 条目内嵌歌词的固定 ID（不是插件，没有 pluginId 可用）。
  static const String embeddedId = '__embedded__';

  /// 候选标识。
  ///
  /// 用户的选择按它记住——**不能按整个候选对象**：插件私域数据（酷狗的
  /// accesskey）在两次搜索之间会变，按对象记住会导致「刚选的又变回默认」。
  final String id;

  /// 产出这个候选的插件 id。
  ///
  /// 同一首歌可能有多个插件提供歌词，取词时必须回到**产出它的那个插件**，
  /// 拿别的插件去取是取不到的。
  final String pluginId;

  /// 候选自己的歌名；null 表示用曲目的歌名。
  final String? title;

  /// 候选的歌手；空表示用曲目的歌手。
  final List<String> artists;

  /// 候选时长；用于和曲目时长比对，差太多时提示「可能不同步」。
  final Duration? duration;

  /// 推荐分 0-100，UI 按 20 分一星换算。
  final int? score;

  /// 插件自报的标签（`逐字` / `翻译` / `音译` / `官方推荐` 等），原样展示。
  final List<String> tags;

  /// 插件私域数据，宿主不解读，取词时原样回传。
  final Map<String, Object?> extra;

  /// 条目自带的歌词（不走插件）；非 null 时 [pluginId] 为空。
  final LyricDoc? embedded;

  /// 是否是条目内嵌歌词（不经过插件）。
  bool get isEmbedded => embedded != null;

  /// 展示用歌名。
  String titleOr(String fallback) {
    final value = title?.trim();
    return value == null || value.isEmpty ? fallback : value;
  }

  /// 展示用歌手串。
  String artistsOr(String fallback) {
    final value = artists.where((e) => e.trim().isNotEmpty).join('、');
    return value.isEmpty ? fallback : value;
  }

  /// 是否有某个标签。
  bool hasTag(String tag) => tags.contains(tag);

  /// 时长与 [reference] 的差是否大到「可能不同步」。
  ///
  /// 5 秒是 EchoMusic 用的阈值：正常版本的时长差一般在 1 秒内，
  /// 超过 5 秒基本是不同版本（前奏长度不同），选错了会整体对不上。
  bool hasLargeDurationDiff(Duration? reference) {
    final mine = duration;
    if (mine == null || reference == null || reference == Duration.zero) {
      return false;
    }
    final diff = (mine - reference).inMilliseconds.abs();
    return diff > const Duration(seconds: 5).inMilliseconds;
  }

  /// 与 [reference] 的时长差，用于展示 `+2s` / `-3s`；无差异返回 null。
  Duration? durationDiff(Duration? reference) {
    final mine = duration;
    if (mine == null || reference == null || reference == Duration.zero) {
      return null;
    }
    final diff = mine - reference;
    // 取整到秒后为 0 就不显示，避免「+0s」这种噪音。
    if (diff.inSeconds == 0) return null;
    return diff;
  }
}
