import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/plugins/compat/lyric_adapter.dart';
import 'package:pomelo/features/playback/data/timed_lyric_parser.dart';
import 'package:pomelo/features/playback/domain/lyric_format.dart';

/// 逐字格式的自动探测与 KRC / YRC 解析。
///
/// 样本全部来自**真实接口**（酷狗 `/download?fmt=krc`、网易云 eapi
/// `/api/song/lyric/v1`），不是手造的理想数据——手造数据最容易漏掉
/// 「一个标签覆盖多个字符」这种真实情况。
void main() {
  group('detectLyricFormat', () {
    test('KRC：行首 [start,dur] + 尖括号字标签', () {
      expect(
        detectLyricFormat('[62220,1530]<0,551,0>夢<551,368,0>な'),
        LyricFormat.krc,
      );
    });

    test('YRC：行首 [start,dur] + 圆括号字标签', () {
      expect(
        detectLyricFormat('[11140,3260](11140,270,0)录(11410,270,0)音'),
        LyricFormat.yrc,
      );
    });

    test('增强 LRC：行首 [mm:ss.xx] + 尖括号绝对时间', () {
      expect(
        detectLyricFormat('[00:12.500]<00:12.500>運<00:12.800>命'),
        LyricFormat.enhancedLrc,
      );
    });

    test('普通行级 LRC 回落到增强 LRC（解析出有行无字）', () {
      expect(
        detectLyricFormat('[00:01.00]只是一句普通歌词\n[00:05.00]第二句'),
        LyricFormat.enhancedLrc,
      );
    });

    test('元数据行不影响探测', () {
      expect(
        detectLyricFormat(
          '[ti:運命の華]\n[ar:トゲナシトゲアリ]\n[language:abc]\n'
          '[12500,4200]<0,300,0>運',
        ),
        LyricFormat.krc,
      );
    });

    test('空文本回落到增强 LRC', () {
      expect(detectLyricFormat(''), LyricFormat.enhancedLrc);
      expect(detectLyricFormat('   \n  '), LyricFormat.enhancedLrc);
    });

    test('KRC 与 YRC 靠字标签区分，不靠行首', () {
      // 两者行首都是 [数字,数字]，只有字标签不同。
      expect(detectLyricFormat('[12500,4200]<0,300,0>運'), LyricFormat.krc);
      expect(detectLyricFormat('[12500,4200](12500,300,0)運'), LyricFormat.yrc);
    });
  });

  group('KRC 解析', () {
    test('字时间是相对行首的偏移，要加上行首', () {
      final lines = TimedLyricParser.parseKrc(
        '[12500,4200]<0,300,0>運<300,400,0>命',
      );
      expect(lines, hasLength(1));
      final line = lines.single;
      expect(line.time, const Duration(milliseconds: 12500));
      expect(line.words[0].time, const Duration(milliseconds: 12500));
      expect(
        line.words[1].time,
        const Duration(milliseconds: 12800),
        reason: '300ms 偏移 + 12500 行首',
      );
    });

    test('字时长用标签里的真实值（含行末字）', () {
      // 真实数据：Lemon 官方歌词。行末「ば」真实 456ms。
      // 旧实现用「到下一个字起点的距离」估算，行末字只能得到 0。
      final line = TimedLyricParser.parseKrc(
        '[62220,1530]<0,551,0>夢<551,368,0>な<919,153,0>ら<1072,456,0>ば',
      ).single;
      expect(line.words.map((w) => w.duration.inMilliseconds).toList(), [
        551,
        368,
        153,
        456,
      ]);
    });

    test('一个标签可以覆盖多个字符（英文单词不按字符切）', () {
      // 真实 KRC：`<0,300,0>Single ` 是一个完整标签。
      final line = TimedLyricParser.parseKrc(
        '[1000,600]<0,300,0>Single <300,300,0>Version',
      ).single;
      expect(line.words, hasLength(2), reason: '两个标签就是两个字，不能按空格再切');
      expect(line.words[0].text, 'Single ');
      expect(line.words[1].text, 'Version');
      expect(line.text, 'Single Version');
    });

    test('首行 BOM 不影响解析', () {
      final lines = TimedLyricParser.parseKrc('﻿[1000,500]<0,500,0>甲');
      expect(lines.single.words.single.text, '甲');
    });

    test('元数据行被跳过，空文本行保留为占位', () {
      final lines = TimedLyricParser.parseKrc(
        '[id:\$00000000]\n[ar:周杰伦]\n[1000,500]\n[2000,500]<0,500,0>甲',
      );
      expect(lines, hasLength(2), reason: '空文本行要保留（间奏占位）');
      expect(lines.first.text.trim(), isEmpty);
      expect(lines.last.words.single.text, '甲');
    });

    test('时长 <= 0 时保持 0，由渲染层兜底', () {
      final line = TimedLyricParser.parseKrc('[1000,500]<0,0,0>甲').single;
      expect(line.words.single.duration, Duration.zero);
    });

    test('多行按时间排序', () {
      final lines = TimedLyricParser.parseKrc(
        '[5000,500]<0,500,0>后\n[1000,500]<0,500,0>前',
      );
      expect(lines.map((l) => l.text).toList(), ['前', '后']);
    });
  });

  group('YRC 解析', () {
    test('字时间是绝对时间，不加行首', () {
      // 真实 YRC 行首 11140，第一个字也是 11140。
      final line = TimedLyricParser.parseYrc(
        '[11140,3260](11140,270,0)录(11410,270,0)音',
      ).single;
      expect(line.words[0].time, const Duration(milliseconds: 11140));
      expect(
        line.words[1].time,
        const Duration(milliseconds: 11410),
        reason: 'YRC 是绝对时间，不能再加一次行首',
      );
    });

    test('一个标签覆盖多个字符（实测 EAS / MUSIC 各占一个标签）', () {
      final line = TimedLyricParser.parseYrc(
        '[13570,600](13570,270,0)EAS (13840,270,0)MUSIC (14110,290,0)LTD',
      ).single;
      expect(line.words, hasLength(3));
      expect(line.words[0].text, 'EAS ');
      expect(line.words[1].text, 'MUSIC ');
      expect(line.words[2].text, 'LTD');
      expect(line.text, 'EAS MUSIC LTD');
    });

    test('字时长用标签里的真实值', () {
      final line = TimedLyricParser.parseYrc(
        '[1000,900](1000,300,0)甲(1300,600,0)乙',
      ).single;
      expect(line.words.map((w) => w.duration.inMilliseconds).toList(), [
        300,
        600,
      ]);
    });

    test('JSON 元数据行（无行首数字标签）被跳过', () {
      // 实测 YRC 前几行是 `{"t":0,"c":[...]}` 形式的 JSON。
      final lines = TimedLyricParser.parseYrc(
        '{"t":0,"c":[{"tx":"作词: "}]}\n'
        '[1000,500](1000,500,0)甲',
      );
      expect(lines, hasLength(1));
      expect(lines.single.words.single.text, '甲');
    });
  });

  group('统一入口 LrcParser.parse', () {
    test('wordByWord 是 KRC 时自动解析出逐字时间轴', () {
      final lines = LrcParser.parse(
        '[00:12.50]運命',
        wordByWord: '[12500,900]<0,300,0>運<300,600,0>命',
      );
      final line = lines.single;
      expect(line.hasWordTiming, isTrue);
      expect(line.words, hasLength(2));
      expect(line.words[1].time, const Duration(milliseconds: 12800));
    });

    test('wordByWord 是 YRC 时自动解析出逐字时间轴', () {
      final lines = LrcParser.parse(
        '[00:12.50]運命',
        wordByWord: '[12500,900](12500,300,0)運(12800,600,0)命',
      );
      final line = lines.single;
      expect(line.hasWordTiming, isTrue);
      expect(line.words[0].time, const Duration(milliseconds: 12500));
    });

    test('wordByWord 是增强 LRC 时仍按老路径解析', () {
      final lines = LrcParser.parse(
        '[00:12.50]運命',
        wordByWord: '[00:12.500]<00:12.500>運<00:12.800>命',
      );
      expect(lines.single.hasWordTiming, isTrue);
    });

    test('KRC 逐字行能与翻译对齐', () {
      final lines = LrcParser.parse(
        '[00:12.50]運命',
        wordByWord: '[12500,900]<0,300,0>運<300,600,0>命',
        translation: '[00:12.50]命运',
      );
      expect(lines.single.hasWordTiming, isTrue);
      expect(lines.single.translation, '命运');
    });

    test('wordByWord 解析失败时退回行级歌词', () {
      final lines = LrcParser.parse('[00:12.50]運命', wordByWord: '这不是任何已知格式');
      expect(lines, hasLength(1), reason: '不能因为逐字失败就没歌词');
      expect(lines.single.hasWordTiming, isFalse);
    });
  });

  group('插件同时给两种逐字字段时的优先级', () {
    test('wordByWord 优先于 wordByWordLrc（新宿主走原始格式）', () {
      // 插件为兼容老宿主会同时给：wordByWord = KRC 原文，
      // wordByWordLrc = 转换后的增强 LRC。适配层按顺序取第一个非空，
      // 所以新宿主拿到的是原文、走 KRC 解析器。
      final doc = lyricFromPlugin({
        'lyric': '[01:02.22]夢な',
        'wordByWord': '[62220,1530]<0,551,0>夢<551,368,0>な',
        'wordByWordLrc': '[01:02.220]<01:02.220,551>夢<01:02.771,368>な',
      });
      expect(doc!.wordByWord, contains('<0,551,0>'), reason: '取到的应是 KRC 原文');
      expect(detectLyricFormat(doc.wordByWord!), LyricFormat.krc);

      final line = LrcParser.parse(
        doc.content,
        wordByWord: doc.wordByWord,
      ).single;
      expect(line.words[1].time, const Duration(milliseconds: 62771));
      expect(line.words.last.duration, const Duration(milliseconds: 368));
    });

    test('只有 wordByWordLrc 时（老插件）仍能解析增强 LRC', () {
      final doc = lyricFromPlugin({
        'lyric': '[01:02.22]夢な',
        'wordByWordLrc': '[01:02.220]<01:02.220,551>夢<01:02.771,368>な',
      });
      expect(doc!.wordByWord, isNotNull, reason: '没有 wordByWord 时取别名');
      expect(detectLyricFormat(doc.wordByWord!), LyricFormat.enhancedLrc);
    });
  });
}
