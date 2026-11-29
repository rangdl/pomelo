import '../../../shared/settings/audio_quality.dart';

/// 从条目自带的字段里取直链（MusicFree 的兜底顺序）。
///
/// 官方在插件未实现 `getMediaSource`、或插件取链失败时，会依次尝试
/// `musicItem.qualities[quality].url` 与 `musicItem.url`。抽成纯函数便于
/// 单测，也避免播放链路里出现重复的取值分支。
///
/// 返回 null 表示没有可用直链：相对路径、空串都不算。
String? directTrackUrl(Map<String, dynamic> item, AudioQuality quality) {
  final qualities = item['qualities'];
  if (qualities is Map) {
    for (final key in _qualityOrder(quality)) {
      final entry = qualities[key];
      final raw = entry is Map ? entry['url'] : entry;
      final url = _nonEmptyAbsoluteUrl(raw);
      if (url != null) return url;
    }
  }
  return _nonEmptyAbsoluteUrl(item['url']);
}

/// 当前档位及其降级顺序。
///
/// 与 MusicFree 一致：请求无损时允许退到低一档，避免因缺少某一档直链
/// 而整首播不了；请求低品时不会反而去用更高档。
List<String> _qualityOrder(AudioQuality quality) => switch (quality) {
  AudioQuality.lossless => const ['super', 'high', 'standard', 'low'],
  AudioQuality.high => const ['high', 'standard', 'low'],
  AudioQuality.standard => const ['standard', 'low'],
  AudioQuality.low => const ['low'],
};

String? _nonEmptyAbsoluteUrl(dynamic raw) {
  if (raw is! String) return null;
  final url = raw.trim();
  if (url.isEmpty) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return null;
  return url;
}
