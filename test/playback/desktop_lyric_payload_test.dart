import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/desktop_lyric_payload.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';

void main() {
  group('DesktopLyricPayload 编解码', () {
    const lines = [
      LyricLine(
        Duration(milliseconds: 120),
        '第一句',
        words: [
          LyricWord(
            Duration(milliseconds: 120),
            '第',
            duration: Duration(milliseconds: 300),
          ),
          LyricWord(
            Duration(milliseconds: 420),
            '一',
            duration: Duration(milliseconds: 250),
          ),
          LyricWord(
            Duration(milliseconds: 670),
            '句',
            duration: Duration(milliseconds: 0),
          ),
        ],
      ),
      LyricLine(Duration(milliseconds: 3200), '第二句'),
    ];

    test('逐字时间轴、偏移与样式完整往返', () {
      const payload = DesktopLyricPayload(
        lines: lines,
        offsetMs: -350,
        fontSize: 36,
        textColor: Color(0xFFFFD54F),
        strokeColor: Color(0xFF111111),
        strokeWidth: 3,
      );

      final decoded = DesktopLyricPayload.tryDecode(payload.encode())!;
      expect(decoded.offsetMs, -350);
      expect(decoded.fontSize, 36);
      expect(decoded.textColor.toARGB32(), 0xFFFFD54F);
      expect(decoded.strokeColor.toARGB32(), 0xFF111111);
      expect(decoded.strokeWidth, 3);
      expect(decoded.lines, hasLength(2));
      expect(decoded.lines.first.text, '第一句');
      expect(decoded.lines.first.time, const Duration(milliseconds: 120));
      expect(decoded.lines.first.words, lines.first.words);
      expect(decoded.lines[1].words, isEmpty);
      expect(decoded.lines[1].time, const Duration(milliseconds: 3200));
    });

    test('空歌词列表也能往返（窗口显示暂无歌词）', () {
      const payload = DesktopLyricPayload(
        lines: [],
        offsetMs: 0,
        fontSize: 30,
        textColor: Color(0xFFFFFFFF),
        strokeColor: Color(0xFF111111),
        strokeWidth: 3,
      );
      final decoded = DesktopLyricPayload.tryDecode(payload.encode())!;
      expect(decoded.lines, isEmpty);
    });

    test('损坏的 JSON / 缺字段返回 null，不抛异常', () {
      expect(DesktopLyricPayload.tryDecode('not json'), isNull);
      expect(DesktopLyricPayload.tryDecode('{}'), isNull);
      expect(DesktopLyricPayload.tryDecode('{"lines": "oops"}'), isNull);
      expect(DesktopLyricPayload.tryDecode('[]'), isNull);
    });

    test('单行缺时间或文本时跳过该行，其余行仍保留', () {
      const raw =
          '{"v":1,"offsetMs":0,"fontSize":30,"textColor":4294967295,'
          '"strokeColor":1118481,"strokeWidth":3,"lines":['
          '{"x":"没有时间"},'
          '{"t":1000,"x":"正常行"}]}';
      final decoded = DesktopLyricPayload.tryDecode(raw)!;
      expect(decoded.lines, hasLength(1));
      expect(decoded.lines.single.text, '正常行');
    });
  });
}
