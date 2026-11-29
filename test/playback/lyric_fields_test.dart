import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/lyric_fields.dart';

/// 歌词字段解析：与 MusicFree 官方 `getLyric` 的取值顺序保持一致。
void main() {
  group('条目自带歌词优先', () {
    test('rawLrc 文本直接用', () {
      final draft = embeddedLyric({'rawLrc': '[00:01.00] hello'});
      expect(draft?.main, '[00:01.00] hello');
    });

    test('lyric 对象里的 rawLrc 与 translation 都能取到', () {
      final draft = embeddedLyric({
        'lyric': {'rawLrc': '[00:01.00] hi', 'translation': '[00:01.00] 你好'},
      });
      expect(draft?.main, '[00:01.00] hi');
      expect(draft?.translation, '[00:01.00] 你好');
    });

    test('废弃的 lrc 字段（文本或 URL）都能取到', () {
      expect(embeddedLyric({'lrc': 'https://lrc.test/a.lrc'})?.main,
          'https://lrc.test/a.lrc');
      expect(embeddedLyric({'lrc': '[00:01.00] text'})?.main, '[00:01.00] text');
    });

    test('lyric 字段优先于 rawLrc（官方把 lyric 当结构化槽位）', () {
      final draft = embeddedLyric({
        'lyric': {'rawLrc': 'from-lyric'},
        'rawLrc': 'from-raw',
      });
      expect(draft?.main, 'from-lyric');
    });

    test('没有自带歌词时返回 null', () {
      expect(embeddedLyric(const {}), isNull);
      expect(embeddedLyric({'rawLrc': ''}), isNull);
      expect(embeddedLyric({'rawLrc': '   '}), isNull);
      expect(embeddedLyric({'lyric': <String, dynamic>{}}), isNull);
    });
  });

  group('解析插件返回值', () {
    test('纯字符串', () {
      expect(parseLyricPayload('[00:01.00] a')?.main, '[00:01.00] a');
      expect(parseLyricPayload(''), isNull);
      expect(parseLyricPayload(null), isNull);
    });

    test('官方 {rawLrc, translation}', () {
      final draft = parseLyricPayload({
        'rawLrc': 'main',
        'translation': 'trans',
      });
      expect(draft?.main, 'main');
      expect(draft?.translation, 'trans');
    });

    test('只有翻译时按原文处理', () {
      final draft = parseLyricPayload({'translation': '只有译文'});
      expect(draft?.main, '只有译文');
    });

    test('兼容 trans 与 content 等别名', () {
      final draft = parseLyricPayload({'content': 'c', 'trans': 't'});
      expect(draft?.main, 'c');
      expect(draft?.translation, 't');
    });

    test('嵌套一层的 Map 也能取到', () {
      final draft = parseLyricPayload({
        'lyric': {'rawLrc': 'nested'},
      });
      expect(draft?.main, 'nested');
    });

    test('非 Map/字符串返回 null', () {
      expect(parseLyricPayload(42), isNull);
      expect(parseLyricPayload([]), isNull);
    });
  });
}
