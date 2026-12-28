/// 一次「解析结果」：可播放地址 + 底层需要的请求头（防盗链 Referer/UA 等）。
class ResolvedSource {
  const ResolvedSource(
    this.url, [
    this.headers,
    this.userAgent,
    this.quality,
    this.sourceIdentity,
    this.expiresAt,
    this.fileSourceId,
    this.filePath,
    this.startMs = 0,
    this.endMs,
  ]);

  final String url;
  final Map<String, String>? headers;

  /// 插件显式指定的 UA（已同时写进 headers，这里保留便于日志）。
  final String? userAgent;

  /// 插件回填的实际音质；未声明时为 null。
  final String? quality;

  /// 实际取到链接的来源 identity（跨来源/兜底时与曲目首选来源不同）。
  final String? sourceIdentity;

  /// 链接过期时间（Unix 毫秒）；未声明时为 null。
  final int? expiresAt;

  /// 文件源来源：文件源 id 与相对路径（`url` 此时可为空串）。
  final int? fileSourceId;
  final String? filePath;

  /// CUE 分轨区间（毫秒）。
  final int startMs;
  final int? endMs;

  /// 是否来自文件源（走 `FileSource.openRead`，不经过插件运行时）。
  bool get isFileSource => fileSourceId != null && (filePath ?? '').isNotEmpty;
}
