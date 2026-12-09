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

/// 按文件头判定音频类型，识别不了返回 null。
///
/// 为什么需要它：缓存文件是按 cacheKey 存的，同一个 key 可能先后由不同插件
/// 或不同兜底源提供，编码并不稳定（酷狗给 MP3、聚合源给 FLAC）。真实类型
/// 只在上游响应头里，而历史缓存没有记录过它，只能靠嗅探补救。
///
/// 只读前 12 个字节，代价可以忽略。
///
/// **ID3 套壳**：不少服务端会给任意格式都套一个 ID3v2 标签（常见于把 FLAC
/// 当 mp3 分发）。此时开头是 `ID3`，真正的格式标识在其后，位置由标签长度
/// 决定，不固定。遇到这种返回 [AudioSniffResult.skipTo]，调用方 seek 到该
/// 偏移再读一段重新嗅。
String? sniffAudioType(List<int> head) => sniffAudioHead(head).type;

/// ID3v2 标签占用的字节数（含 10 字节头）；不是 ID3 或长度不合法时返回 null。
///
/// 长度字段是 **synchsafe** 编码：4 个字节各只用低 7 位，最高位恒为 0。
int? id3TagLength(List<int> head) {
  if (head.length < 10) return null;
  if (!(head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33)) return null;
  final size =
      (head[6] & 0x7F) << 21 |
      (head[7] & 0x7F) << 14 |
      (head[8] & 0x7F) << 7 |
      (head[9] & 0x7F);
  // footer 标志（ID3v2.4 第 5 字节 bit4）会让真实标签体多 10 字节。
  final hasFooter = head.length > 5 && (head[5] & 0x10) != 0;
  return 10 + size + (hasFooter ? 10 : 0);
}

/// 嗅探结果：要么直接得出类型，要么指示「跳到 [skipTo] 再读一段」。
class AudioSniffResult {
  const AudioSniffResult._({this.type, this.skipTo});

  /// 判定出的 MIME；为 null 且 [skipTo] 也为 null 表示认不出来。
  final String? type;

  /// 需要跳过多少字节再嗅一次（目前只用于 ID3 套壳）。
  final int? skipTo;

  static const unknown = AudioSniffResult._();
}

AudioSniffResult sniffAudioHead(List<int> head) {
  bool startsWith(List<int> magic, [int offset = 0]) {
    if (head.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (head[offset + i] != magic[i]) return false;
    }
    return true;
  }

  // ID3 标签：不能直接当成 MP3——套壳的可能是 FLAC。
  // 返回需要跳过的长度，让调用方 seek 过去看真正的格式标识。
  final id3 = id3TagLength(head);
  if (id3 != null) return AudioSniffResult._(skipTo: id3);

  // FLAC："fLaC"
  if (startsWith(const [0x66, 0x4C, 0x61, 0x43])) {
    return const AudioSniffResult._(type: 'audio/flac');
  }
  // MP3 帧同步：0xFF 后高三位为 111。
  if (head.length >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0) {
    return const AudioSniffResult._(type: 'audio/mpeg');
  }
  // OggS
  if (startsWith(const [0x4F, 0x67, 0x67, 0x53])) {
    return const AudioSniffResult._(type: 'audio/ogg');
  }
  // ftyp（MP4/M4A/ALAC）
  if (startsWith(const [0x66, 0x74, 0x79, 0x70], 4)) {
    return const AudioSniffResult._(type: 'audio/mp4');
  }
  // RIFF....WAVE
  if (startsWith(const [0x52, 0x49, 0x46, 0x46]) &&
      startsWith(const [0x57, 0x41, 0x56, 0x45], 8)) {
    return const AudioSniffResult._(type: 'audio/wav');
  }
  return AudioSniffResult.unknown;
}

String guessImageType(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  if (path.endsWith('.png')) return 'image/png';
  if (path.endsWith('.webp')) return 'image/webp';
  if (path.endsWith('.gif')) return 'image/gif';
  return 'image/jpeg';
}
