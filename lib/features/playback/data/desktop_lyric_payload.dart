import 'dart:convert';
import 'dart:ui' show Color;

import 'lrc_parser.dart';

/// 主窗口 → 桌面歌词窗口的歌词载荷（JSON）。
///
/// 只包含歌词行、时间偏移与渲染样式；播放位置走单独的轻量消息
/// （`setPosition`），避免每个进度事件都重新序列化整首歌词。
class DesktopLyricPayload {
  const DesktopLyricPayload({
    required this.lines,
    required this.offsetMs,
    required this.fontSize,
    required this.textColor,
    required this.strokeColor,
    required this.strokeWidth,
  });

  final List<LyricLine> lines;

  /// 用户设置的歌词偏移（毫秒）。
  final int offsetMs;

  final double fontSize;
  final Color textColor;
  final Color strokeColor;
  final double strokeWidth;

  String encode() {
    return jsonEncode({
      'v': 1,
      'offsetMs': offsetMs,
      'fontSize': fontSize,
      'textColor': textColor.toARGB32(),
      'strokeColor': strokeColor.toARGB32(),
      'strokeWidth': strokeWidth,
      'lines': [for (final line in lines) _encodeLine(line)],
    });
  }

  /// 从 JSON 解码；内容损坏时返回 null（窗口显示占位而不是崩溃）。
  static DesktopLyricPayload? tryDecode(String raw) {
    try {
      final root = jsonDecode(raw);
      if (root is! Map) return null;
      final rawLines = root['lines'];
      if (rawLines is! List) return null;
      final lines = <LyricLine>[];
      for (final rawLine in rawLines) {
        final line = _decodeLine(rawLine);
        if (line != null) lines.add(line);
      }
      return DesktopLyricPayload(
        lines: lines,
        offsetMs: _intOf(root['offsetMs']) ?? 0,
        fontSize: _doubleOf(root['fontSize']) ?? 30,
        textColor: _colorOf(root['textColor']) ?? const Color(0xFFFFFFFF),
        strokeColor: _colorOf(root['strokeColor']) ?? const Color(0xFF111111),
        strokeWidth: _doubleOf(root['strokeWidth']) ?? 3,
      );
    } catch (_) {
      return null;
    }
  }

  static Map<String, Object?> _encodeLine(LyricLine line) {
    return {
      't': line.time.inMilliseconds,
      'x': line.text,
      if (line.words.isNotEmpty)
        'w': [
          for (final word in line.words)
            {
              't': word.time.inMilliseconds,
              'd': word.duration.inMilliseconds,
              'x': word.text,
            },
        ],
    };
  }

  static LyricLine? _decodeLine(Object? raw) {
    if (raw is! Map) return null;
    final text = raw['x'];
    final time = _intOf(raw['t']);
    if (text is! String || time == null) return null;
    final words = <LyricWord>[];
    final rawWords = raw['w'];
    if (rawWords is List) {
      for (final rawWord in rawWords) {
        if (rawWord is! Map) continue;
        final wordText = rawWord['x'];
        final wordTime = _intOf(rawWord['t']);
        if (wordText is! String || wordTime == null) continue;
        words.add(
          LyricWord(
            Duration(milliseconds: wordTime),
            wordText,
            duration: Duration(milliseconds: _intOf(rawWord['d']) ?? 0),
          ),
        );
      }
    }
    return LyricLine(Duration(milliseconds: time), text, words: words);
  }

  static int? _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return null;
  }

  static double? _doubleOf(Object? value) {
    if (value is num) return value.toDouble();
    return null;
  }

  static Color? _colorOf(Object? value) {
    final argb = _intOf(value);
    if (argb == null) return null;
    return Color(argb);
  }
}
