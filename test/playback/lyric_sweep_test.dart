import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/playback/domain/lyric_sweep.dart';
import 'package:pomelo/features/playback/domain/lyric_sweep_clock.dart';
import 'package:pomelo/features/playback/presentation/lyric_sweep_line.dart';

/// 逐字扫光的纯算法。
///
/// 这些断言锁住的是「扫光」与「到点变色」的本质区别：
/// - 前端位置在**字与字之间连续演进**（不是按字跳）；
/// - 前端前后各有一条**羽化过渡带**（不是硬边界）；
/// - 字间空白**不占推进距离**（否则每个空格都会让光带卡一下）。
void main() {
  group('LyricSweepPath：墨迹路径', () {
    test('合并重叠与相接区间', () {
      final path = LyricSweepPath(const [
        LyricInkSpan(0, 10),
        LyricInkSpan(5, 20), // 与上段重叠
        LyricInkSpan(20, 30), // 与上段相接
        LyricInkSpan(40, 50),
      ]);
      expect(path.spanCount, 2, reason: '0~10 / 5~20 / 20~30 全并成一段，40-50 单独一段');
      expect(path.totalInk, 40, reason: '合并后墨迹总长 = 30 + 10');
    });

    test('过滤非法区间（非有限 / end<=start）', () {
      final path = LyricSweepPath([
        LyricInkSpan(double.nan, 10),
        LyricInkSpan(5, 5),
        LyricInkSpan(10, 5),
        LyricInkSpan(0, 20),
      ]);
      expect(path.spanCount, 1);
      expect(path.totalInk, 20);
    });

    test('空输入是空路径', () {
      expect(LyricSweepPath(const []).isEmpty, isTrue);
      expect(LyricSweepPath(const [LyricInkSpan(5, 5)]).isEmpty, isTrue);
    });

    test('phase=0 时光带前端在首段之前 feather/2', () {
      final path = LyricSweepPath(const [LyricInkSpan(10, 50)]);
      expect(path.frontX(0, feather: 8), closeTo(10 - 4, 0.001));
    });

    test('phase=1 时光带前端在末段之后 feather/2', () {
      final path = LyricSweepPath(const [LyricInkSpan(10, 50)]);
      expect(path.frontX(1, feather: 8), closeTo(50 + 4, 0.001));
    });

    test('phase=0.5 落在墨迹中点', () {
      final path = LyricSweepPath(const [LyricInkSpan(10, 50)]);
      // 行程域 = 40 + 8，中点距离 = (40+8)*0.5 - 4 = 20 → x = 10 + 20。
      expect(path.frontX(0.5, feather: 8), closeTo(30, 0.001));
    });

    test('间隙处瞬时跨越，不占推进距离', () {
      // 两段墨迹各 10px，中间 30px 空白。总墨迹 = 20。
      final path = LyricSweepPath(const [
        LyricInkSpan(0, 10),
        LyricInkSpan(40, 50),
      ]);
      expect(path.totalInk, 20);
      // 相位 0.5（feather=0）→ 墨迹中点 → 第二段起点。
      expect(path.frontX(0.5, feather: 0), closeTo(40, 0.001));
      // 相位 0.51 → 刚过第二段起点一点点；若是按宽度推进，会落在 25.5 的空白里。
      expect(path.frontX(0.51, feather: 0), closeTo(40.2, 0.001));
    });

    test('相位越界被钳制', () {
      final path = LyricSweepPath(const [LyricInkSpan(0, 10)]);
      expect(path.frontX(-1, feather: 0), path.frontX(0, feather: 0));
      expect(path.frontX(2, feather: 0), path.frontX(1, feather: 0));
    });

    test('空路径返回 0，不抛异常', () {
      expect(LyricSweepPath(const []).frontX(0.5, feather: 8), 0);
    });
  });

  group('sweepFeather：羽化宽度', () {
    test('字宽或时长非法时退回基线，绝不返回 0', () {
      for (final width in [0.0, -5.0, double.nan]) {
        final feather = sweepFeather(
          fontSize: 20,
          rowHeightFactor: 1.3,
          wordWidth: width,
          wordDuration: const Duration(milliseconds: 200),
        );
        expect(
          feather,
          greaterThan(0),
          reason: '字宽 $width 时返回 0 会让渐变退化成硬边界（= 到点变色）',
        );
      }
      final zeroDuration = sweepFeather(
        fontSize: 20,
        rowHeightFactor: 1.3,
        wordWidth: 20,
        wordDuration: Duration.zero,
      );
      expect(zeroDuration, greaterThan(0));
    });

    test('基线在 12~18 之间', () {
      final feather = sweepFeather(
        fontSize: 20,
        rowHeightFactor: 1.3,
        wordWidth: 20,
        wordDuration: Duration.zero,
      );
      expect(feather, inInclusiveRange(12, 18));
    });

    test('慢字羽化窄于快字', () {
      // 同宽的三个字，时长越长速度越慢。
      final slow = sweepFeather(
        fontSize: 20,
        rowHeightFactor: 1.3,
        wordWidth: 20,
        wordDuration: const Duration(milliseconds: 1200),
      );
      final fast = sweepFeather(
        fontSize: 20,
        rowHeightFactor: 1.3,
        wordWidth: 20,
        wordDuration: const Duration(milliseconds: 100),
      );
      expect(slow, lessThan(fast), reason: '慢字过渡带要更窄（边缘更锐利），否则长音看起来一直是糊的');
    });

    test('结果钳制在字号 0.12~1.2 倍之间', () {
      for (final width in [1.0, 20.0, 500.0]) {
        for (final ms in [50, 500, 5000]) {
          final feather = sweepFeather(
            fontSize: 20,
            rowHeightFactor: 1.3,
            wordWidth: width,
            wordDuration: Duration(milliseconds: ms),
          );
          expect(feather, inInclusiveRange(20 * 0.12, 20 * 1.2));
        }
      }
    });
  });

  group('sweepRampFor：4 停渐变', () {
    final rect = ui.Rect.fromLTWH(0, 0, 100, 20);

    test('光带在行中：两个中间停点夹出一条过渡带', () {
      final ramp = sweepRampFor(
        rect: rect,
        front: 50,
        feather: 10,
        active: const ui.Color(0xFFFFFFFF),
        inactive: const ui.Color(0x66FFFFFF),
      );
      expect(ramp, isNotNull);
      // t0 = (50-5)/100 = 0.45，t1 = (50+5)/100 = 0.55。
      expect(ramp!.stops, [
        0.0,
        closeTo(0.45, 0.001),
        closeTo(0.55, 0.001),
        1.0,
      ]);
      expect(ramp.colors.length, 4);
      expect(ramp.colors[0], ramp.colors[1], reason: '光带左侧是纯已唱色');
      expect(ramp.colors[2], ramp.colors[3], reason: '光带右侧是纯未唱色');
      expect(
        ramp.colors[1],
        isNot(ramp.colors[2]),
        reason: '两个中间停点颜色必须不同，否则整行一个色（看不见渐变）',
      );
    });

    test('光带完全在行外时退化（返回 null），由调用方画整行纯色', () {
      expect(
        sweepRampFor(
          rect: rect,
          front: -50,
          feather: 10,
          active: const ui.Color(0xFFFFFFFF),
          inactive: const ui.Color(0x66FFFFFF),
        ),
        isNull,
        reason: '整行都在未播侧',
      );
      expect(
        sweepRampFor(
          rect: rect,
          front: 150,
          feather: 10,
          active: const ui.Color(0xFFFFFFFF),
          inactive: const ui.Color(0x66FFFFFF),
        ),
        isNull,
        reason: '整行都在已播侧',
      );
    });

    test('宽矩形也能算出合法停点（不因宽度溢出退化）', () {
      final wide = ui.Rect.fromLTWH(0, 0, 900, 20);
      final ramp = sweepRampFor(
        rect: wide,
        front: 450,
        feather: 16,
        active: const ui.Color(0xFFFFFFFF),
        inactive: const ui.Color(0x66FFFFFF),
      );
      expect(ramp, isNotNull);
      // 停点必须单调不减，否则 LinearGradient 会断言失败。
      for (var i = 1; i < ramp!.stops.length; i++) {
        expect(ramp.stops[i], greaterThanOrEqualTo(ramp.stops[i - 1]));
      }
    });

    test('羽化非法时退化', () {
      expect(
        sweepRampFor(
          rect: rect,
          front: 50,
          feather: 0,
          active: const ui.Color(0xFFFFFFFF),
          inactive: const ui.Color(0x66FFFFFF),
        ),
        isNull,
      );
    });
  });

  _clockTests();
  _renderTests();
}

/// 本地时钟：两次位置事件之间按帧推进。
void _clockTests() {
  group('LyricSweepClock：逐帧插值', () {
    test('运行中按经过时间推进，不等位置事件', () {
      final clock = LyricSweepClock()..sync(const Duration(seconds: 1));
      clock.start();
      clock.tick(const Duration(milliseconds: 16));
      expect(clock.position, const Duration(milliseconds: 1016));
      clock.tick(const Duration(milliseconds: 500));
      expect(clock.position, const Duration(milliseconds: 1500));
    });

    test('小幅位置事件不回拨，大跳（seek）重置基准', () {
      final clock = LyricSweepClock()..sync(const Duration(seconds: 1));
      clock.start();
      clock.tick(const Duration(milliseconds: 500));
      // 事件比本地时钟晚 80ms：忽略，保持连续。
      clock.sync(const Duration(milliseconds: 1420));
      expect(clock.position, const Duration(milliseconds: 1500));
      // seek 到 10s：大跳，重置基准。
      clock.sync(const Duration(seconds: 10));
      expect(clock.position, const Duration(seconds: 10));
      clock.tick(const Duration(milliseconds: 1100));
      expect(clock.position, const Duration(milliseconds: 10600));
    });

    test('暂停停止推进，恢复从冻结处继续', () {
      final clock = LyricSweepClock()..sync(const Duration(seconds: 2));
      clock.start();
      clock.tick(const Duration(milliseconds: 400));
      expect(clock.position, const Duration(milliseconds: 2400));
      clock.stop();
      clock.tick(const Duration(seconds: 5)); // 暂停期间不再推进
      expect(clock.position, const Duration(milliseconds: 2400));
      clock.start();
      clock.tick(const Duration(milliseconds: 100));
      expect(clock.position, const Duration(milliseconds: 2500));
    });

    test('未运行时的位置事件直接改基准（暂停中 seek）', () {
      final clock = LyricSweepClock()..sync(const Duration(seconds: 1));
      clock.sync(const Duration(seconds: 5));
      expect(clock.position, const Duration(seconds: 5));
      expect(clock.running, isFalse);
    });
  });
}

/// 渲染层：真的走了扫光路径，且渐变参数随播放位置变化。
///
/// 不做像素采样：`RepaintBoundary.toImage` 在无 GPU 的测试环境里不可靠
/// （会挂住不返回）。这里改为断言渲染路径本身——扫光行必须是 `CustomPaint`，
/// 且换一个播放位置（含一个字形-颜色映射变化的中间位置）应触发重绘。
///
/// 渐变的「数学正确性」由上面的纯算法组覆盖（4 停、两中间停点颜色不同、
/// 羽化不退化）。两组加起来才能证明「界面上真的是一条渐变光带」。
void _renderTests() {
  testWidgets('逐字行走扫光渲染，非逐字行不走', (tester) async {
    final timed = LrcParser.parseLines('[00:00.000]<00:00.000>一<00:00.500>二')
        .single;
    expect(timed.hasWordTiming, isTrue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              height: 40,
              child: LyricSweepLine(
                line: timed,
                position: const Duration(milliseconds: 250),
                style: const TextStyle(fontSize: 24, color: Colors.white),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 扫光行内部必须有 CustomPaint（渐变在画布上画）。
    expect(find.byType(CustomPaint), findsWidgets);
    // 而且不应残留 Text.rich 形式的逐字分段：那是旧的「到点变色」路径。
    final texts = tester.widgetList<Text>(find.byType(Text));
    for (final text in texts) {
      expect(text.textSpan, isNull, reason: '扫光不该再用 TextSpan 逐字着色（那就是「到点变色」）');
    }
  });

  testWidgets('播放位置跨过字边界时会重绘', (tester) async {
    final line = LrcParser.parseLines('[00:00.000]<00:00.000>一<00:00.500>二')
        .single;

    Widget build(Duration position) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 200,
            height: 40,
            child: LyricSweepLine(
              line: line,
              position: position,
              style: const TextStyle(fontSize: 24, color: Colors.white),
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(build(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    final first = tester
        .widget<CustomPaint>(find.byType(CustomPaint).last)
        .painter;

    await tester.pumpWidget(build(const Duration(milliseconds: 400)));
    await tester.pumpAndSettle();
    final second = tester
        .widget<CustomPaint>(find.byType(CustomPaint).last)
        .painter;

    expect(first, isNot(same(second)), reason: '播放位置变化应构造新的 painter，否则光带不会动');
    expect(
      (first as dynamic).shouldRepaint(second),
      isTrue,
      reason: '同类型 painter 之间也要判定需要重绘（位置变了）',
    );
  });

  testWidgets('playing 时 Ticker 推进，暂停后停止且可正常 settle', (tester) async {
    final line = LrcParser.parseLines('[00:00.000]<00:00.000>一<00:01.000>二')
        .single;

    Widget build({required bool playing}) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 200,
            height: 40,
            child: LyricSweepLine(
              line: line,
              position: const Duration(milliseconds: 100),
              style: const TextStyle(fontSize: 24, color: Colors.white),
              playing: playing,
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(build(playing: true));
    await tester.pump(const Duration(milliseconds: 300));
    // 切到暂停：Ticker 应停止，pumpAndSettle 不会因持续调度帧超时。
    await tester.pumpWidget(build(playing: false));
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 1),
    );
    expect(find.byType(CustomPaint), findsWidgets);
  });
}
