/// 歌词内容。
///
/// 兼容层只负责把插件返回值归一成这个结构；若是 URL，
/// 下载与解析仍由播放层处理（兼容层不做网络请求）。
class LyricDoc {
  const LyricDoc({required this.content, this.translation});

  /// LRC 原文，或 LRC 文件的 http(s) 地址。
  final String content;

  /// 翻译歌词（同样是带时间戳的 LRC 文本）。
  final String? translation;

  /// 是否为空（空文本视为没有歌词）。
  bool get isEmpty => content.trim().isEmpty;

  /// 内容是否为远程地址。
  bool get isRemote {
    final uri = Uri.tryParse(content.trim());
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }
}
