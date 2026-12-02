import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/lyric_adapter.dart';

/// 歌词字段解析：与 MusicFree 官方 `getLyric` 的取值顺序保持一致。
void main() {
  group('条目自带歌词优先', () {
    test('rawLrc 文本直接用', () {
      final doc = embeddedLyricOf({'rawLrc': '[00:01.00] hello'});
      expect(doc?.content, '[00:01.00] hello');
    });

    test('lyric 对象里的 rawLrc 与 translation 都能取到', () {
      final doc = embeddedLyricOf({
        'lyric': {'rawLrc': '[00:01.00] hi', 'translation': '[00:01.00] 你好'},
      });
      expect(doc?.content, '[00:01.00] hi');
      expect(doc?.translation, '[00:01.00] 你好');
    });

    test('废弃的 lrc 字段（文本或 URL）都能取到', () {
      expect(
        embeddedLyricOf({'lrc': 'https://lrc.test/a.lrc'})?.content,
        'https://lrc.test/a.lrc',
      );
      expect(
        embeddedLyricOf({'lrc': '[00:01.00] text'})?.content,
        '[00:01.00] text',
      );
    });

    test('lyric 字段优先于 rawLrc（官方把 lyric 当结构化槽位）', () {
      final doc = embeddedLyricOf({
        'lyric': {'rawLrc': 'from-lyric'},
        'rawLrc': 'from-raw',
      });
      expect(doc?.content, 'from-lyric');
    });

    test('没有自带歌词时返回 null', () {
      expect(embeddedLyricOf(const {}), isNull);
      expect(embeddedLyricOf({'rawLrc': ''}), isNull);
      expect(embeddedLyricOf({'rawLrc': '   '}), isNull);
      expect(embeddedLyricOf({'lyric': <String, dynamic>{}}), isNull);
    });
  });

  group('解析插件返回值', () {
    test('纯字符串', () {
      expect(lyricFromPlugin('[00:01.00] a')?.content, '[00:01.00] a');
      expect(lyricFromPlugin(''), isNull);
      expect(lyricFromPlugin(null), isNull);
    });

    test('官方 {rawLrc, translation}', () {
      final doc = lyricFromPlugin({'rawLrc': 'main', 'translation': 'trans'});
      expect(doc?.content, 'main');
      expect(doc?.translation, 'trans');
    });

    test('只有翻译时按原文处理', () {
      final doc = lyricFromPlugin({'translation': '只有译文'});
      expect(doc?.content, '只有译文');
    });

    test('兼容 trans 与 content 等别名', () {
      final doc = lyricFromPlugin({'content': 'c', 'trans': 't'});
      expect(doc?.content, 'c');
      expect(doc?.translation, 't');
    });

    test('嵌套一层的 Map 也能取到', () {
      final doc = lyricFromPlugin({
        'lyric': {'rawLrc': 'nested'},
      });
      expect(doc?.content, 'nested');
    });

    test('非 Map/字符串返回 null', () {
      expect(lyricFromPlugin(42), isNull);
      expect(lyricFromPlugin([]), isNull);
    });
  });
}
