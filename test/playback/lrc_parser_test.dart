import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';

void main() {
  test('解析主歌词并保留原有行为', () {
    final lines = LrcParser.parse('''
[ti:标题]
[00:01.00]第一句
[00:05.50][00:09.00]重复句
''');
    expect(lines.length, 3);
    expect(lines[0].text, '第一句');
    expect(lines[0].time, const Duration(seconds: 1));
    expect(lines[1].time, const Duration(seconds: 5, milliseconds: 500));
    expect(lines[1].text, '重复句');
    expect(lines[1].translation, isNull);
  });

  test('翻译按时间戳对齐，对不上的行保持无翻译', () {
    final lines = LrcParser.parse(
      '[00:01.00]你好\n[00:05.00]再见\n[00:09.00]只有原文',
      translation: '[00:01.00]Hello\n[00:05.10]Bye',
    );
    expect(lines[0].translation, 'Hello');
    // 100ms 误差在容差内，视为同一句。
    expect(lines[1].translation, 'Bye');
    expect(lines[2].translation, isNull);
  });

  test('翻译时间明显偏离时不误配', () {
    final lines = LrcParser.parse(
      '[00:01.00]第一句\n[00:20.00]第二句',
      translation: '[00:01.00]One',
    );
    expect(lines[0].translation, 'One');
    expect(lines[1].translation, isNull);
  });

  test('没有翻译时原样返回', () {
    final lines = LrcParser.parse('[00:01.00]独白');
    expect(lines.single.translation, isNull);
    expect(
      LrcParser.parse('[00:01.00]独白', translation: '  ').single.translation,
      isNull,
    );
  });

  test('activeIndex 定位当前行', () {
    final lines = LrcParser.parse('[00:01.00]a\n[00:05.00]b');
    expect(LrcParser.activeIndex(lines, const Duration(seconds: 3)), 0);
    expect(LrcParser.activeIndex(lines, const Duration(seconds: 6)), 1);
    expect(LrcParser.activeIndex(const [], Duration.zero), -1);
  });

  group('逐字歌词', _wordTimingTests);
  _romanizationTests();
}

void _wordTimingTests() {
  test('增强 LRC 解析出逐字时间轴', () {
    final lines = LrcParser.parseLines(
      '[00:12.500]<00:12.500>運<00:12.800>命<00:13.200>の<00:13.700>華',
    );
    expect(lines, hasLength(1));
    final line = lines.single;
    // 行级文本必须等于逐字片段拼接，否则折行预算与实际绘制会错位。
    expect(line.text, '運命の華');
    expect(line.hasWordTiming, isTrue);
    expect(line.words.map((w) => w.text).join(), line.text);
    expect(line.words[0].time, const Duration(milliseconds: 12500));
    expect(line.words[1].time, const Duration(milliseconds: 12800));
    expect(line.words.last.time, const Duration(milliseconds: 13700));
  });

  test('逐字标签自带时长时直接用（行末字也是真实时长）', () {
    // KRC / YRC 有作者标注的真实演唱时长，插件转换时带上；行末字不能因为
    // 「没有下一个字」就变成 0 —— 那会让长音提前唱完、光带拖在后面。
    final line = LrcParser.parseLines(
      '[01:02.220]<01:02.220,551>夢<01:02.771,368>な<01:03.139,153>ら<01:03.292,456>ば',
    ).single;
    expect(line.words[0].duration, const Duration(milliseconds: 551));
    expect(line.words[1].duration, const Duration(milliseconds: 368));
    expect(
      line.words[3].duration,
      const Duration(milliseconds: 456),
      reason: '行末字的真实时长',
    );
  });

  test('标签无时长时退回「到下一个字起点」的估算', () {
    // 老插件、手写增强 LRC 走这条。最后一个字仍然拿不到，保持 0 由渲染层兜底。
    final line = LrcParser.parseLines(
      '[00:12.500]<00:12.500>運<00:12.800>命<00:13.200>の<00:13.700>華',
    ).single;
    expect(line.words[0].duration, const Duration(milliseconds: 300));
    expect(line.words[1].duration, const Duration(milliseconds: 400));
    expect(line.words[2].duration, const Duration(milliseconds: 500));
    expect(line.words.last.duration, Duration.zero);
  });

  test('自带时长优先于估算（即使估算值不同）', () {
    // 字间有间隔的场景：估算是 900ms（含间隔），真实时长只有 400ms。
    final line = LrcParser.parseLines(
      '[00:01.000]<00:01.000,400>甲<00:01.900,400>乙',
    ).single;
    expect(
      line.words[0].duration,
      const Duration(milliseconds: 400),
      reason: '必须用真实时长，不能把字间间隔算进来',
    );
    expect(line.words[1].duration, const Duration(milliseconds: 400));
  });

  test('只有行级时间戳时没有逐字时间轴', () {
    final line = LrcParser.parseLines('[00:01.00]普通一句').single;
    expect(line.hasWordTiming, isFalse);
    expect(line.text, '普通一句');
  });

  test('单个逐字标签不算逐字（避免整行提前全亮）', () {
    final line = LrcParser.parseLines('[00:01.00]<00:01.00>整句').single;
    expect(line.hasWordTiming, isFalse);
    // 标签仍要从文本里剥掉，否则会把尖括号显示给用户。
    expect(line.text, '整句');
  });

  test('逐字歌词优先于行级歌词，翻译仍按时间戳对齐', () {
    final lines = LrcParser.parse(
      '[00:12.50]运命の华',
      translation: '[00:12.50]命运之花',
      wordByWord: '[00:12.500]<00:12.500>運<00:12.800>命',
    );
    expect(lines.single.hasWordTiming, isTrue);
    expect(lines.single.translation, '命运之花');
  });

  test('逐字歌词为空时退回行级歌词', () {
    final lines = LrcParser.parse('[00:01.00]行级', wordByWord: '');
    expect(lines.single.text, '行级');
    expect(lines.single.hasWordTiming, isFalse);
  });
}

void _romanizationTests() {
  group('音译', () {
    test('音译按时间戳对齐，与翻译互不干扰', () {
      final lines = LrcParser.parse(
        '[00:01.00]こんにちは\n[00:05.00]さようなら',
        translation: '[00:01.00]你好\n[00:05.00]再见',
        romanization: '[00:01.00]konnichiwa\n[00:05.00]sayounara',
      );
      expect(lines[0].translation, '你好');
      expect(lines[0].romanization, 'konnichiwa');
      expect(lines[1].translation, '再见');
      expect(lines[1].romanization, 'sayounara');
    });

    test('只有音译没有翻译时，翻译保持 null', () {
      final lines = LrcParser.parse(
        '[00:01.00]こんにちは',
        romanization: '[00:01.00]konnichiwa',
      );
      expect(lines.single.translation, isNull);
      expect(lines.single.romanization, 'konnichiwa');
    });

    test('音译对不上的行保持 null，不会串到相邻行', () {
      final lines = LrcParser.parse(
        '[00:01.00]第一句\n[00:20.00]第二句',
        romanization: '[00:01.00]first',
      );
      expect(lines[0].romanization, 'first');
      expect(lines[1].romanization, isNull);
    });

    test('逐字歌词 + 翻译 + 音译三者共存', () {
      final lines = LrcParser.parse(
        '[00:01.00]運命',
        translation: '[00:01.00]命运',
        romanization: '[00:01.00]unmei',
        wordByWord: '[00:01.000]<00:01.000>運<00:01.400>命',
      );
      final line = lines.single;
      expect(line.hasWordTiming, isTrue, reason: '逐字优先');
      expect(line.translation, '命运');
      expect(line.romanization, 'unmei');
    });

    test('withRomanization 保留逐字与翻译', () {
      const line = LyricLine(
        Duration(seconds: 1),
        '運命',
        translation: '命运',
        words: [LyricWord(Duration(seconds: 1), '運')],
      );
      final next = line.withRomanization('unmei');
      expect(next.romanization, 'unmei');
      expect(next.translation, '命运', reason: '不能把翻译弄丢');
      expect(next.words, line.words, reason: '不能把逐字时间轴弄丢');
    });
  });
}
