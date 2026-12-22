/// 本地音乐库播放源的共享约定。
///
/// 「边听边存」把完整缓存归档进本地库后，会往 `Track.trackSources` 追加
/// 一条本地来源（`pluginId == [kLocalPluginId]`），`TrackSource.id` 存归档
/// 文件的绝对路径。播放时 [SourceResolver] 遇到该插件 id 直接返回本地路径，
/// 再由 [MediaProxyServer] 以 HTTP 提供给播放器（支持 Range）。
///
/// 放在 `shared/` 是因为媒体库、取链、代理、UI 都要认识这个约定，
/// 但它不依赖任何 feature。
library;

/// 本地音乐库播放源的插件 id（固定约定，不是真实插件）。
const String kLocalPluginId = 'local';

/// 本地来源的 identity 前缀：`local:<绝对路径>`。
///
/// 与 [TrackSource.identity] 的规则一致（`sourceKey` 为空时用
/// `<pluginId>:<id>`），这里只做说明性常量，避免各处硬编码。
const String kLocalIdentityPrefix = '$kLocalPluginId:';

/// 归档文件名前缀：`<歌名> - <歌手>.<ext>`，空字段自动省略。
///
/// 只负责拼一个「人能看懂」的文件名，不含路径分隔符与非法字符；
/// 重名由调用方追加序号解决。
String localArchiveFileName({
  required String title,
  required String artist,
  required String extension,
}) {
  String clean(String text) => text
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final safeTitle = clean(title);
  final safeArtist = clean(artist);
  final base = switch ((safeTitle.isEmpty, safeArtist.isEmpty)) {
    (true, true) => '未知歌曲',
    (true, false) => safeArtist,
    (false, true) => safeTitle,
    (false, false) => '$safeTitle - $safeArtist',
  };
  // 过长文件名在部分文件系统上会失败；保留前 120 个字符足够辨识。
  final clipped = base.length > 120 ? base.substring(0, 120) : base;
  return '$clipped.$extension';
}

/// 从 MIME 类型推断归档文件扩展名（不依赖路径）。
String audioExtensionOfMime(String? mime) {
  final lower = (mime ?? '').toLowerCase();
  if (lower.startsWith('audio/flac') || lower == 'audio/x-flac') return 'flac';
  if (lower.startsWith('audio/mp4') ||
      lower.startsWith('audio/x-m4a') ||
      lower.startsWith('audio/m4a')) {
    return 'm4a';
  }
  if (lower.startsWith('audio/ogg') || lower.startsWith('audio/opus')) {
    return 'ogg';
  }
  if (lower.startsWith('audio/wav') || lower.startsWith('audio/x-wav')) {
    return 'wav';
  }
  if (lower.startsWith('audio/aac')) return 'aac';
  if (lower.startsWith('audio/webm')) return 'webm';
  return 'mp3';
}

/// MIME 类型是否属于音频容器（归档时据此决定是否写标签/是否可播放）。
bool isAudioMime(String? mime) {
  final lower = (mime ?? '').toLowerCase();
  return lower.startsWith('audio/') || lower.startsWith('video/');
}
