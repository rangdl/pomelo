import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/playback/domain/lyric_wrap_plan.dart';

void main() {
  group('LyricWrapPlan.wrap', () {
    test('短句不折行', () {
      expect(LyricWrapPlan.wrap('你好世界'), ['你好世界']);
    });

    test('空内容返回空列表', () {
      expect(LyricWrapPlan.wrap(''), isEmpty);
      expect(LyricWrapPlan.wrap('   '), isEmpty);
    });

    test('中文长句按视觉宽度折行，不丢字', () {
      // 每个汉字算 2 个单位，maxUnits=10 → 每行 5 个字。
      const text = '一二三四五六七八九十一二';
      final rows = LyricWrapPlan.wrap(text, maxUnits: 10);
      expect(rows.length, greaterThan(1));
      // 关键：折行不能丢内容，否则用户看到的歌词就是缺的。
      expect(rows.join(), text);
      for (final row in rows) {
        expect(row.length, lessThanOrEqualTo(5));
      }
    });

    test('中英混排按视觉宽度而非字符数折行', () {
      // 中文 2 单位、拉丁 1 单位：同样 maxUnits，中文行应比英文行短。
      final cn = LyricWrapPlan.wrap('中' * 20, maxUnits: 20);
      final en = LyricWrapPlan.wrap('a' * 20, maxUnits: 20);
      expect(cn.length, greaterThan(1));
      expect(en.length, 1);
    });

    test('标点不会出现在行首', () {
      // '这是一句歌词，下一句接上'，maxUnits=12 → 每行 6 个汉字。
      // 第 6 个汉字后正好满额，逗号被挤到下一行开头。
      // 断言的是「逗号不在行首」这个可读性要求，而不是「逗号一定在行尾」：
      // 标点本身占 2 单位，能不能留在上一行取决于它是否刚好放得下。
      final rows = LyricWrapPlan.wrap('这是一句歌词，下一句接上', maxUnits: 12);
      for (final row in rows.skip(1)) {
        expect(row.startsWith('，'), isFalse);
      }
      expect(rows.join(), '这是一句歌词，下一句接上');
    });

    test('标点放得下时留在上一行末尾', () {
      // maxUnits=14 时 6 个汉字（12）+ 逗号（2）正好放得下。
      final rows = LyricWrapPlan.wrap('这是一句歌词，下一句接上', maxUnits: 14);
      expect(rows.first.endsWith('，'), isTrue);
    });

    test('优先在空格后断行', () {
      // 'hello world again'：maxUnits=11 时 'hello world' 正好 11 单位，
      // 再加空格就超了——所以只能断在第一个空格之后，得到 'hello'。
      // 关键是它断在词边界而不是硬切出 'hello worl'。
      final rows = LyricWrapPlan.wrap('hello world again', maxUnits: 11);
      expect(rows.first, 'hello');
      expect(rows.join(' ').replaceAll('  ', ' '), 'hello world again');
    });

    test('空格能放下时整词保留', () {
      // maxUnits=13 时 'hello world'（11）+ 空格（1）都放得下。
      final rows = LyricWrapPlan.wrap('hello world again', maxUnits: 13);
      expect(rows.first, 'hello world');
    });

    test('maxUnits 过小时不崩溃、仍不丢字', () {
      const text = '一二三四五';
      final rows = LyricWrapPlan.wrap(text, maxUnits: 1);
      expect(rows.join(), text);
    });
  });

  group('LyricWrapPlan.rowCount', () {
    test('与 wrap 的行数一致', () {
      const text = '一二三四五六七八九十一二三四五六';
      for (final units in [4, 8, 12, 20, 40]) {
        expect(
          LyricWrapPlan.rowCount(text, maxUnits: units),
          LyricWrapPlan.wrap(text, maxUnits: units).length,
        );
      }
    });

    test('空内容也算 1 行（纯音乐占位「♪」）', () {
      expect(LyricWrapPlan.rowCount(''), 1);
    });
  });

  group('LyricRowGeometry', () {
    test('第 i 行的顶边等于前 i 行高度之和', () {
      final geometry = LyricRowGeometry(
        rowCounts: [1, 2, 1, 3],
        lineHeight: 34,
      );
      expect(geometry.offsetAt(0), 0);
      expect(geometry.offsetAt(1), 34);
      expect(geometry.offsetAt(2), 34 * 3); // 第 1 行占了 2 个视觉行
      expect(geometry.offsetAt(3), 34 * 4);
    });

    test('总高度等于各行高度之和', () {
      final geometry = LyricRowGeometry(rowCounts: [1, 2, 1], lineHeight: 34);
      expect(geometry.totalHeight, 34 * 4);
    });

    test('居中偏移把目标行放在视口正中', () {
      final geometry = LyricRowGeometry(rowCounts: [1, 1, 1], lineHeight: 34);
      const viewport = 300.0;
      const padTop = (300 - 34) / 2; // 与 LyricScrollView 的留白一致
      final offset = geometry.centerOffsetFor(
        1,
        viewportHeight: viewport,
        paddingTop: padTop,
      );
      // 第 1 行顶边在内容坐标 34+padTop，中心再 +17；滚动后应落在视口中心。
      expect(offset, padTop + 34 + 17 - viewport / 2);
    });

    test('越界索引返回 0 而不是抛异常', () {
      final geometry = LyricRowGeometry(rowCounts: [1], lineHeight: 34);
      expect(geometry.heightAt(-1), 0);
      expect(geometry.heightAt(9), 0);
      expect(geometry.offsetAt(9), 0);
      expect(
        geometry.centerOffsetFor(9, viewportHeight: 100, paddingTop: 10),
        0,
      );
    });
  });

  group('LrcParser.activeIndex 的歌词偏移', () {
    final lines = LrcParser.parseLines(
      '[00:01.00]第一句\n[00:05.00]第二句\n[00:09.00]第三句',
    );

    test('不传偏移时行为与改动前一致', () {
      expect(LrcParser.activeIndex(lines, const Duration(seconds: 0)), 0);
      expect(LrcParser.activeIndex(lines, const Duration(seconds: 1)), 0);
      expect(LrcParser.activeIndex(lines, const Duration(seconds: 5)), 1);
    });

    test('正偏移让歌词延后出现', () {
      // 播放到 5.5s，偏移 +1s → 按 4.5s 查找 → 仍是第一句。
      // 这正对应用户说「歌词快了」时把偏移往正拨的直觉。
      expect(
        LrcParser.activeIndex(
          lines,
          const Duration(milliseconds: 5500),
          offset: const Duration(seconds: 1),
        ),
        0,
      );
      // 到 6.0s 才进入第二句。
      expect(
        LrcParser.activeIndex(
          lines,
          const Duration(seconds: 6),
          offset: const Duration(seconds: 1),
        ),
        1,
      );
    });

    test('负偏移让歌词提前出现', () {
      // 播放到 4.5s，偏移 -1s → 按 5.5s 查找 → 已经是第二句。
      expect(
        LrcParser.activeIndex(
          lines,
          const Duration(milliseconds: 4500),
          offset: const Duration(seconds: -1),
        ),
        1,
      );
    });

    test('偏移超过第一句时间时仍返回第 0 行，不会返回 -1', () {
      expect(
        LrcParser.activeIndex(
          lines,
          const Duration(seconds: 2),
          offset: const Duration(seconds: 5),
        ),
        0,
      );
    });

    test('空歌词返回 -1', () {
      expect(LrcParser.activeIndex(const [], Duration.zero), -1);
    });
  });
}
