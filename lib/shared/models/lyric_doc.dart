/// 歌词内容。
///
/// 兼容层只负责把插件返回值归一成这个结构；若是 URL，
/// 下载与解析仍由播放层处理（兼容层不做网络请求）。
class LyricDoc {
  const LyricDoc({
    required this.content,
    this.translation,
    this.romanization,
    this.wordByWord,
  });

  /// LRC 原文，或 LRC 文件的 http(s) 地址。
  final String content;

  /// 翻译歌词（同样是带时间戳的 LRC 文本）。
  final String? translation;

  /// 音译 / 罗马音歌词（带时间戳的 LRC 文本），可选。
  ///
  /// 与 [translation] 并列：日语歌常常同时有中文翻译与罗马音，两者要能
  /// 分别开关。数据来源是酷狗 KRC 的 `[language:]` 里 `type=0` 的 section。
  final String? romanization;

  /// 逐字歌词（增强 LRC，行内带 `<mm:ss.xxx>` 标签），可选。
  ///
  /// 与 [content] 分开存的原因：行级歌词是兜底，任何情况下都能显示；
  /// 逐字歌词是增强，解析失败时应当**静默退回行级**而不是让整首歌没歌词。
  /// 若把逐字标签混进 [content]，一处格式错误就会拖垮整个显示。
  ///
  /// 来源有两种：插件直接返回增强 LRC（PM 的 `wordByWord` 字段），或宿主把
  /// 平台的原始逐字格式（网易云 YRC / 酷狗 KRC）转换成增强 LRC 后填入。
  final String? wordByWord;

  /// 是否为空（空文本视为没有歌词）。
  bool get isEmpty => content.trim().isEmpty;

  /// 内容是否为远程地址。
  bool get isRemote {
    final uri = Uri.tryParse(content.trim());
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }
}
