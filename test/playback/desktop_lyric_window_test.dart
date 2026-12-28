import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/desktop_lyric_payload.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/playback/presentation/desktop_lyric_window.dart';
import 'package:pomelo/features/playback/presentation/lyric_sweep_line.dart';

const _wordLine = LyricLine(
  Duration(milliseconds: 100),
  '第一句',
  words: [
    LyricWord(
      Duration(milliseconds: 100),
      '第',
      duration: Duration(milliseconds: 200),
    ),
    LyricWord(
      Duration(milliseconds: 300),
      '一',
      duration: Duration(milliseconds: 200),
    ),
    LyricWord(
      Duration(milliseconds: 500),
      '句',
      duration: Duration(milliseconds: 200),
    ),
  ],
);

const _plainLine = LyricLine(Duration(seconds: 3), '第二句');

DesktopLyricPayload _payload({
  List<LyricLine> lines = const [_wordLine, _plainLine],
  int offsetMs = 0,
}) {
  return DesktopLyricPayload(
    lines: lines,
    offsetMs: offsetMs,
    fontSize: 30,
    textColor: const Color(0xFFFFFFFF),
    strokeColor: const Color(0xFF111111),
    strokeWidth: 3,
  );
}

void main() {
  group('DesktopLyricWindowView', () {
    testWidgets('无歌词时显示占位文案', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: null,
              position: Duration.zero,
            ),
          ),
        ),
      );
      expect(find.text('暂无歌词'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: _payload(lines: const []),
              position: Duration.zero,
            ),
          ),
        ),
      );
      expect(find.text('暂无歌词'), findsOneWidget);
    });

    testWidgets('逐字行复用 LyricSweepLine，普通行走文字渲染', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: _payload(),
              position: const Duration(milliseconds: 400),
            ),
          ),
        ),
      );
      // 描边层显示整行文本；扫光层用 CustomPaint 绘制，文字同源。
      expect(find.text('第一句'), findsOneWidget);
      expect(find.byType(LyricSweepLine), findsOneWidget);

      // 播到第二句（普通 LRC 行，无逐字时间轴）：不再画扫光，改为普通 Text。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: _payload(),
              position: const Duration(seconds: 3, milliseconds: 500),
            ),
          ),
        ),
      );
      expect(find.text('第二句'), findsNWidgets(2)); // 描边 + 正文
      expect(find.byType(LyricSweepLine), findsNothing);
    });

    testWidgets('歌词偏移参与当前行判定与扫光位置', (tester) async {
      // +1000ms 偏移（歌词延后）：3.5s 时实际查找位置是 2.5s，仍在第一句。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: _payload(offsetMs: 1000),
              position: const Duration(milliseconds: 3500),
            ),
          ),
        ),
      );
      expect(find.text('第一句'), findsOneWidget);

      // 4.2s → 查找位置 3.2s，已进入第二句。
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DesktopLyricWindowView(
              payload: _payload(offsetMs: 1000),
              position: const Duration(milliseconds: 4200),
            ),
          ),
        ),
      );
      expect(find.text('第二句'), findsNWidgets(2));
    });
  });

  group('DesktopLyricWindowApp 通道', () {
    const channel = MethodChannel('pomelo/desktop_lyric_view');

    testWidgets('启动上报 ready，接收 setLyric / setPosition 后更新歌词', (tester) async {
      final calls = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      await tester.pumpWidget(const DesktopLyricWindowApp());
      expect(calls.map((c) => c.method), contains('ready'));
      expect(find.text('暂无歌词'), findsOneWidget);

      final codec = const StandardMethodCodec();
      Future<void> pushNative(String method, Object? args) async {
        await messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
      }

      await pushNative('setLyric', _payload().encode());
      await pushNative('setPosition', 400);
      await tester.pump();

      expect(find.text('第一句'), findsOneWidget);
      expect(find.byType(LyricSweepLine), findsOneWidget);

      await pushNative('setPosition', 3500);
      await tester.pump();
      expect(find.text('第二句'), findsNWidgets(2));

      // 损坏载荷回退占位，不崩溃。
      await pushNative('setLyric', 'broken');
      await tester.pump();
      expect(find.text('暂无歌词'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
