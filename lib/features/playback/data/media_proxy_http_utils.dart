/// 本地媒体代理共用的 HTTP 工具。
///
/// 从 `media_proxy_server.dart` 拆出：这些函数无状态、不碰文件句柄，
/// 音频与封面两条服务线都用得到。拆开之后单测可以直接覆盖 Range 解析。
library;

import 'dart:async';
import 'dart:io';

File coverFile(Directory root, String cacheId) => File(
  '${root.path}${Platform.pathSeparator}cover'
  '${Platform.pathSeparator}$cacheId',
);

void applyHeaders(HttpClientRequest request, Map<String, String>? headers) {
  const defaultUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Safari/537.36';
  // UA 大小写不敏感：MusicFree 插件常写成小写 `user-agent`，
  // 只精确匹配 `User-Agent` 会让防盗链 UA 丢失，CDN 直接回 403。
  String? userAgent;
  headers?.forEach((key, value) {
    if (key.toLowerCase() == 'user-agent') userAgent = value;
  });
  request.headers.set(
    HttpHeaders.userAgentHeader,
    (userAgent != null && userAgent!.trim().isNotEmpty)
        ? userAgent!
        : defaultUa,
  );
  headers?.forEach((key, value) {
    final lower = key.toLowerCase();
    if (lower == 'user-agent' || lower == 'range') return;
    try {
      request.headers.set(key, value);
    } catch (_) {
      // 非法头（如 Host）忽略。
    }
  });
}

Future<bool> hasContent(File file, {int minBytes = 1}) async {
  try {
    return await file.exists() && await file.length() >= minBytes;
  } catch (_) {
    return false;
  }
}

/// 上游响应是否可能是音频（用于决定要不要落盘）。
///
/// 有些 CDN 会返回 application/octet-stream，也一并放行；html/json 等错误页
/// 则明确排除。
bool looksLikeAudio(String mimeType) {
  if (mimeType.isEmpty) return true;
  final lower = mimeType.toLowerCase();
  return lower.startsWith('audio/') ||
      lower.startsWith('video/') ||
      lower == 'application/octet-stream' ||
      lower == 'binary/octet-stream';
}

void respondNotFound(HttpRequest request) {
  unawaited(() async {
    try {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } catch (_) {
      // 忽略。
    }
  }());
}

(int, int)? parseRange(String? header, int total) {
  if (header == null || !header.startsWith('bytes=')) return null;
  final spec = header.substring(6).split(',').first.trim();
  final dash = spec.indexOf('-');
  if (dash < 0) return null;
  final startText = spec.substring(0, dash).trim();
  final endText = spec.substring(dash + 1).trim();
  var start = startText.isEmpty ? -1 : int.tryParse(startText) ?? -1;
  var end = endText.isEmpty ? -1 : int.tryParse(endText) ?? -1;
  if (start < 0 && end > 0) {
    // 后缀范围：最后 end 个字节。
    start = total - end;
    end = total - 1;
  } else if (start >= 0 && end < 0) {
    end = total - 1;
  }
  if (start < 0 || start >= total) return null;
  if (end >= total) end = total - 1;
  if (end < start) return null;
  return (start, end);
}

String guessAudioType(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  if (path.endsWith('.flac')) return 'audio/flac';
  if (path.endsWith('.m4a') || path.endsWith('.mp4')) return 'audio/mp4';
  if (path.endsWith('.ogg') || path.endsWith('.opus')) return 'audio/ogg';
  if (path.endsWith('.wav')) return 'audio/wav';
  return 'audio/mpeg';
}

String guessImageType(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  if (path.endsWith('.png')) return 'image/png';
  if (path.endsWith('.webp')) return 'image/webp';
  if (path.endsWith('.gif')) return 'image/gif';
  return 'image/jpeg';
}
