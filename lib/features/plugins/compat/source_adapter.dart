import '../../../shared/models/media_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/settings/audio_quality.dart';
import 'raw_utils.dart';

/// 把插件 `getMediaSource` 的返回值归一成宿主 [MediaSource]。
///
/// 插件可能直接返回字符串，也可能返回 `{url, headers, userAgent, quality}`。
/// 宿主的播放引擎只关心地址与请求头：UA 会被合进 headers。
MediaSource? mediaSourceFromPlugin(dynamic raw) {
  if (raw == null) return null;
  if (raw is String) {
    final url = raw.trim();
    return url.isEmpty ? null : MediaSource(url: url);
  }
  if (raw is! Map) return null;
  final url = firstText(raw, const ['url', 'link']);
  if (url.isEmpty) return null;
  final headers = <String, String>{};
  final rawHeaders = raw['headers'];
  if (rawHeaders is Map) {
    for (final entry in rawHeaders.entries) {
      headers['${entry.key}'] = '${entry.value}';
    }
  }
  final userAgent = firstText(raw, const ['userAgent']);
  if (userAgent.isNotEmpty) {
    headers.removeWhere((key, _) => key.toLowerCase() == 'user-agent');
    headers['User-Agent'] = userAgent;
  }
  final quality = firstText(raw, const ['quality']);
  return MediaSource(
    url: url,
    headers: headers,
    quality: quality.isEmpty ? null : quality,
    expiresAt: _expiresAtOf(raw['expiresAt']),
  );
}

/// 解析 `expiresAt`：Unix 毫秒（数字或数字字符串），非法值按未过期处理。
int? _expiresAtOf(dynamic raw) {
  if (raw == null) return null;
  if (raw is int) return raw > 0 ? raw : null;
  if (raw is num) return raw > 0 ? raw.round() : null;
  if (raw is String) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final value = int.tryParse(text) ?? double.tryParse(text)?.round();
    if (value == null || value <= 0) return null;
    return value;
  }
  return null;
}

/// 从曲目自带的直链字段里取可播地址（MusicFree 的兜底顺序）。
///
/// 插件未实现 `getMediaSource`、或取链失败时，依次尝试
/// `qualities[quality].url` 与 `url`。相对路径、空串都不算有效直链。
///
/// [source] 指定具体来源时读该来源的 raw；缺省读首选来源。
MediaSource? directSourceOf(
  Track track,
  AudioQuality quality, {
  TrackSource? source,
}) {
  final raw = (source ?? track.primarySource)?.raw ?? const <String, Object?>{};
  final qualities = raw['qualities'];
  if (qualities is Map) {
    for (final key in _qualityOrder(quality)) {
      final entry = qualities[key];
      final candidate = entry is Map ? entry['url'] : entry;
      final url = _absoluteUrl(candidate);
      if (url != null) return MediaSource(url: url);
    }
  }
  final fallback = _absoluteUrl(raw['url']);
  return fallback == null ? null : MediaSource(url: fallback);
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

String? _absoluteUrl(dynamic raw) {
  if (raw is! String) return null;
  final url = raw.trim();
  if (url.isEmpty) return null;
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return null;
  return url;
}
