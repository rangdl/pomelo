import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/playback/presentation/lyric_scroll_view.dart';
import 'package:pomelo/features/playback/presentation/lyric_sweep_line.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/shared/settings/lyric_offset.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

/// 歌词折行的渲染层回归。
///
/// 纯逻辑测试（`lyric_wrap_plan_test.dart`）只能证明「算出该折几行」，
/// 证明不了「界面上真的没被截断」。这里用真实布局验证两件事：
/// 1. 长句完整显示，不再是 `maxLines: 1` 的省略号；
/// 2. 折行后行高按实际内容撑开，相邻行不会重叠。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late SettingsStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_lyric_render');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    store = await SettingsStore.open();
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// 构造歌词视图。
  ///
  /// [width] 必须显式收窄：默认测试窗口 800px 宽，长句根本不会折行，
  /// 折行相关的断言会全部落空（断言「比单行高」时拿到的是 26，因为
  /// 一行都没折）。
  Widget build(
    List<LyricLine> lines, {
    double width = 240,
    Stream<Duration>? positions,
  }) {
    return ProviderScope(
      overrides: [
        settingsStoreProvider.overrideWithValue(store),
        lyricLinesProvider.overrideWith((ref) async => lines),
      ],
      child: MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: SizedBox(
              width: width,
              height: 400,
              child: LyricScrollView(
                positionStream: positions ?? const Stream<Duration>.empty(),
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('长歌词完整显示，不被省略号截断', (tester) async {
    const longText = '这是一句非常非常长的中文歌词它以前会被硬截断成省略号';
    await tester.pumpWidget(build([const LyricLine(Duration.zero, longText)]));
    await tester.pumpAndSettle();

    // 文本 widget 的 data 必须是完整原文——折行由软换行完成，
    // 不是靠 ellipsis 截断。这一条直接锁住改动前的缺陷。
    final text = tester.widget<Text>(find.text(longText));
    expect(text.data, longText);
    expect(text.overflow, isNot(TextOverflow.ellipsis));
    expect(text.softWrap, isTrue);
  });

  testWidgets('折行后的行比单行更高', (tester) async {
    const longText = '这是一句非常非常长的中文歌词它以前会被硬截断成省略号';
    await tester.pumpWidget(build([const LyricLine(Duration.zero, longText)]));
    await tester.pumpAndSettle();

    // 单行高度是 34；折成多行后应明显更高。
    final size = tester.getSize(find.byType(Text).first);
    expect(size.height, greaterThan(34));
  });

  testWidgets('行槽位高度按该行真实字号预算，不留大片空白', (tester) async {
    // 混合长短行：长句折行、短句单行。预算若统一按当前行的 20sp 算，
    // 非当前行（15sp）的槽位会明显偏大，列表里出现空洞。
    // 这里断言「槽位高度 - 文本高度」的余量是合理的行内留白，
    // 而不是预算错位造成的几十像素空档。
    final lines = [
      const LyricLine(Duration(seconds: 0), '短句'),
      const LyricLine(Duration(seconds: 1), '这是一句非常非常长的中文歌词它以前会被硬截断成省略号'),
    ];
    await tester.pumpWidget(build(lines));
    await tester.pumpAndSettle();

    for (final line in lines) {
      final finder = find.text(line.text);
      expect(finder, findsOneWidget);
      final textRect = tester.getRect(finder);
      // 槽位是文本的最近一层 SizedBox（ListView 按几何给的高度）。
      final slot = find
          .ancestor(of: finder, matching: find.byType(SizedBox))
          .evaluate();
      var slotHeight = textRect.height;
      for (final element in slot) {
        final h = (element.renderObject as RenderBox).size.height;
        if (h >= textRect.height) {
          slotHeight = h;
          break;
        }
      }
      final slack = slotHeight - textRect.height;
      expect(
        slack,
        lessThan(30),
        reason:
            '「${line.text}」槽位 $slotHeight、文本 ${textRect.height}，'
            '余量 $slack 过大，说明折行预算与真实字号对不上',
      );
    }
  });

  testWidgets('多行歌词不会互相重叠', (tester) async {
    final lines = [
      for (var i = 0; i < 5; i++)
        LyricLine(Duration(seconds: i), '第 $i 行这是一句同样很长的歌词用来触发折行看看会不会重叠'),
    ];
    await tester.pumpWidget(build(lines));
    await tester.pumpAndSettle();

    // ListView 只构建视口内的行，不能假设 5 行都在。
    // 直接对「实际渲染出来的可见行」两两检查纵向不交叠。
    final rects = <Rect>[];
    for (final line in lines) {
      final finder = find.text(line.text);
      if (finder.evaluate().isEmpty) continue;
      rects.add(tester.getRect(finder.first));
    }
    expect(rects.length, greaterThan(1), reason: '至少要有两行可见才能验证重叠');
    rects.sort((a, b) => a.top.compareTo(b.top));
    for (var i = 1; i < rects.length; i++) {
      expect(
        rects[i].top,
        greaterThanOrEqualTo(rects[i - 1].bottom - 0.5),
        reason: '可见行 ${i - 1} 与 $i 重叠了',
      );
    }
  });

  testWidgets('歌词偏移影响高亮的行', (tester) async {
    final lines = [
      const LyricLine(Duration(seconds: 1), '第一句'),
      const LyricLine(Duration(seconds: 5), '第二句'),
    ];
    final controller = StreamController<Duration>.broadcast();
    addTearDown(controller.close);
    final offset = _FixedLyricOffset(0);

    // 同一个 ProviderScope 里改值，不重建整棵树：
    // 重建会让 StreamBuilder 重新订阅，之前 add 进广播流的事件就丢了。
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          lyricLinesProvider.overrideWith((ref) async => lines),
          lyricOffsetProvider.overrideWith(() => offset),
        ],
        child: MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: SizedBox(
              width: 240,
              height: 400,
              child: LyricScrollView(positionStream: controller.stream),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 播放到 5.5 秒：不偏移时是第二句。
    controller.add(const Duration(milliseconds: 5500));
    await tester.pumpAndSettle();
    expect(_fontSizeOf(tester, '第二句'), 20, reason: '不偏移时第二句应是当前行');

    // 同样位置，偏移 +2 秒 → 按 3.5 秒查找 → 退回第一句。
    offset.value = 2000;
    offset.refresh();
    await tester.pumpAndSettle();
    expect(_fontSizeOf(tester, '第一句'), 20, reason: '偏移 +2 秒后第一句应重新成为当前行');
  });

  testWidgets('当前行有逐字时间轴时用扫光渲染（不是逐字分段着色）', (tester) async {
    // 两个字的逐字歌词：第一个字 1.0s，第二个字 1.5s。
    //
    // 这里断言的是「用了 LyricSweepLine 这条渲染路径」，而不是具体像素：
    // 扫光是一条连续的光带（CustomPaint + 渐变），逐字断言「每个 TextSpan
    // 什么颜色」已经不适用了。光带算法本身由 lyric_sweep_test.dart 覆盖。
    final lines = [
      const LyricLine(
        Duration(seconds: 1),
        '你好',
        words: [
          LyricWord(Duration(seconds: 1), '你'),
          LyricWord(Duration(milliseconds: 1500), '好'),
        ],
      ),
    ];
    final controller = StreamController<Duration>.broadcast();
    addTearDown(controller.close);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          lyricLinesProvider.overrideWith((ref) async => lines),
        ],
        child: MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: SizedBox(
              width: 240,
              height: 400,
              child: LyricScrollView(positionStream: controller.stream),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    controller.add(const Duration(milliseconds: 1200));
    await tester.pumpAndSettle();

    expect(
      find.byType(LyricSweepLine),
      findsOneWidget,
      reason: '当前行有逐字时间轴时必须走扫光渲染',
    );
  });

  testWidgets('非当前行不走扫光（只有当前行做逐字扫光）', (tester) async {
    final lines = [
      const LyricLine(
        Duration(seconds: 1),
        '第一句',
        words: [
          LyricWord(Duration(seconds: 1), '第'),
          LyricWord(Duration(seconds: 2), '一'),
          LyricWord(Duration(seconds: 3), '句'),
        ],
      ),
      const LyricLine(Duration(seconds: 10), '第二句'),
    ];
    final controller = StreamController<Duration>.broadcast();
    addTearDown(controller.close);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          lyricLinesProvider.overrideWith((ref) async => lines),
        ],
        child: MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: SizedBox(
              width: 240,
              height: 400,
              child: LyricScrollView(positionStream: controller.stream),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 播到第二句：此时第一句不是当前行，不该有扫光。
    controller.add(const Duration(seconds: 11));
    await tester.pumpAndSettle();
    expect(
      find.byType(LyricSweepLine),
      findsNothing,
      reason: '第二句没有逐字数据，第一句也不是当前行',
    );
  });

  testWidgets('没有逐字时间轴时用普通 Text，不产生逐字分段', (tester) async {
    final lines = [const LyricLine(Duration(seconds: 1), '整句歌词')];
    await tester.pumpWidget(build(lines));
    await tester.pumpAndSettle();

    // 行级歌词走 Text，逐字走 Text.rich；这里断言没有分段结构。
    expect(find.text('整句歌词'), findsOneWidget);
    final text = tester.widget<Text>(find.text('整句歌词'));
    expect(text.textSpan, isNull, reason: '行级歌词不应产生 TextSpan');
  });
}

/// 取某行歌词当前渲染的字号（20 = 当前行，15 = 非当前行）。
double? _fontSizeOf(WidgetTester tester, String text) {
  return tester
      .widget<AnimatedDefaultTextStyle>(
        find
            .ancestor(
              of: find.text(text),
              matching: find.byType(AnimatedDefaultTextStyle),
            )
            .first,
      )
      .style
      .fontSize;
}

/// 可控的假 Notifier：测试里不写盘，改 [value] 后调用 `refresh()` 生效。
class _FixedLyricOffset extends LyricOffsetNotifier {
  _FixedLyricOffset(this.value);

  int value;

  @override
  int build() => value;

  /// 改值并通知监听者（模拟用户在设置里拖动滑杆）。
  void refresh() {
    state = value;
  }
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}
