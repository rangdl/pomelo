import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/desktop_lyric_sync.dart';
import 'package:pomelo/features/playback/data/desktop_lyric_payload.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/shared/platform/desktop_lyric_window.dart';
import 'package:pomelo/shared/settings/desktop_lyric.dart';

class _FakeHost implements DesktopLyricWindowHost {
  final List<String> calls = [];
  final List<String> payloads = [];
  final List<int> positions = [];
  final _bounds = StreamController<DesktopLyricBounds>.broadcast();

  double? lastX;
  double? lastY;
  bool? lastLocked;
  bool? lastClickThrough;

  @override
  bool get isSupported => true;

  @override
  Future<void> show({double? x, double? y}) async {
    calls.add('show');
    lastX = x;
    lastY = y;
  }

  @override
  Future<void> hide() async {
    calls.add('hide');
  }

  @override
  Future<void> setOptions({
    required bool locked,
    required bool clickThrough,
  }) async {
    calls.add('setOptions');
    lastLocked = locked;
    lastClickThrough = clickThrough;
  }

  @override
  Future<void> setLyric(String payloadJson) async {
    calls.add('setLyric');
    payloads.add(payloadJson);
  }

  @override
  Future<void> setPosition(Duration position) async {
    calls.add('setPosition');
    positions.add(position.inMilliseconds);
  }

  @override
  Stream<DesktopLyricBounds> get boundsChanged => _bounds.stream;

  @override
  void dispose() {
    _bounds.close();
  }
}

const _lines = [
  LyricLine(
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
  ),
  LyricLine(Duration(seconds: 3), '第二句'),
];

void main() {
  group('DesktopLyricSync 窗口开关', () {
    test('未启用时只缓存歌词与位置，不下发任何窗口指令', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      sync.setLines(_lines, offsetMs: 200);
      sync.setPosition(const Duration(milliseconds: 500));
      sync.applySettings(const DesktopLyricSettings());
      expect(host.calls, isEmpty);
      expect(sync.isShown, isFalse);
    });

    test('启用时按 show → 选项 → 歌词 → 位置 的顺序补发完整状态', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      sync.setLines(_lines, offsetMs: 200);
      sync.setPosition(const Duration(milliseconds: 500));

      sync.applySettings(
        const DesktopLyricSettings(
          enabled: true,
          locked: true,
          clickThrough: true,
          fontSize: DesktopLyricFontSize.large,
          textColor: DesktopLyricColor.yellow,
          strokeColor: DesktopLyricColor.black,
          positionX: 120,
          positionY: 360,
        ),
      );

      expect(host.calls, ['show', 'setOptions', 'setLyric', 'setPosition']);
      expect(host.lastX, 120);
      expect(host.lastY, 360);
      expect(host.lastLocked, isTrue);
      expect(host.lastClickThrough, isTrue);
      expect(host.positions.single, 500);

      final payload = DesktopLyricPayload.tryDecode(host.payloads.single)!;
      expect(payload.lines, hasLength(2));
      expect(payload.lines.first.words, hasLength(3));
      expect(payload.offsetMs, 200);
      expect(payload.fontSize, 36);
      expect(
        payload.textColor.toARGB32(),
        DesktopLyricColor.yellow.color.toARGB32(),
      );
      expect(
        payload.strokeColor.toARGB32(),
        DesktopLyricColor.black.color.toARGB32(),
      );
      expect(payload.strokeWidth, kDesktopLyricStrokeWidth);
    });

    test('关闭时隐藏并清缓存，再次启用会重发全部状态', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      const on = DesktopLyricSettings(enabled: true);
      sync.setLines(_lines, offsetMs: 0);
      sync.setPosition(const Duration(milliseconds: 100));
      sync.applySettings(on);
      host.calls.clear();

      sync.applySettings(const DesktopLyricSettings());
      expect(host.calls, ['hide']);
      expect(sync.isShown, isFalse);

      // 关闭期间的进度与歌词变化不下发，但会被记住。
      sync.setPosition(const Duration(milliseconds: 900));
      sync.setLines(_lines, offsetMs: 100);
      expect(host.calls, ['hide']);

      sync.applySettings(on);
      expect(host.calls.sublist(1), [
        'show',
        'setOptions',
        'setLyric',
        'setPosition',
      ]);
      expect(host.positions.last, 900);
      expect(DesktopLyricPayload.tryDecode(host.payloads.last)!.offsetMs, 100);
    });
  });

  group('DesktopLyricSync 去重', () {
    test('相同歌词/样式/位置不重复下发', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      const on = DesktopLyricSettings(enabled: true);
      sync.setLines(_lines, offsetMs: 0);
      sync.setPosition(const Duration(milliseconds: 100));
      sync.applySettings(on);
      host.calls.clear();

      sync.setLines(_lines, offsetMs: 0);
      sync.setPosition(const Duration(milliseconds: 100));
      sync.applySettings(on);
      expect(host.calls, isEmpty);
    });

    test('位置保存只改坐标时不重发歌词与窗口指令', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      const on = DesktopLyricSettings(enabled: true);
      sync.setLines(_lines, offsetMs: 0);
      sync.applySettings(on);
      host.calls.clear();

      sync.applySettings(on.copyWith(positionX: 300, positionY: 200));
      expect(host.calls, isEmpty, reason: '坐标只由原生窗口自身移动，无需重发');
    });

    test('进度变化只发 setPosition，不发整首歌词', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      sync.setLines(_lines, offsetMs: 0);
      sync.applySettings(const DesktopLyricSettings(enabled: true));
      host.calls.clear();
      host.positions.clear();

      sync.setPosition(const Duration(milliseconds: 120));
      sync.setPosition(const Duration(milliseconds: 120));
      sync.setPosition(const Duration(milliseconds: 440));
      expect(host.calls, ['setPosition', 'setPosition']);
      expect(host.positions, [120, 440]);
    });

    test('样式、偏移变化只重发歌词载荷', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      const on = DesktopLyricSettings(enabled: true);
      sync.setLines(_lines, offsetMs: 0);
      sync.applySettings(on);
      host.calls.clear();

      sync.applySettings(
        on.copyWith(
          fontSize: DesktopLyricFontSize.huge,
          textColor: DesktopLyricColor.cyan,
          strokeColor: DesktopLyricColor.white,
        ),
      );
      expect(host.calls, ['setLyric']);
      final payload = DesktopLyricPayload.tryDecode(host.payloads.last)!;
      expect(payload.fontSize, 44);
      expect(
        payload.textColor.toARGB32(),
        DesktopLyricColor.cyan.color.toARGB32(),
      );
      expect(
        payload.strokeColor.toARGB32(),
        DesktopLyricColor.white.color.toARGB32(),
      );

      host.calls.clear();
      sync.setLines(_lines, offsetMs: -400);
      expect(host.calls, ['setLyric']);
      expect(DesktopLyricPayload.tryDecode(host.payloads.last)!.offsetMs, -400);
    });

    test('锁定与穿透变化只发 setOptions', () {
      final host = _FakeHost();
      final sync = DesktopLyricSync(host);
      final on = const DesktopLyricSettings(enabled: true);
      sync.setLines(_lines, offsetMs: 0);
      sync.applySettings(on);
      host.calls.clear();

      final locked = on.copyWith(locked: true);
      sync.applySettings(locked);
      expect(host.calls, ['setOptions']);
      expect(host.lastLocked, isTrue);
      expect(host.lastClickThrough, isFalse);

      final through = locked.copyWith(clickThrough: true);
      sync.applySettings(through);
      expect(host.calls, ['setOptions', 'setOptions']);
      expect(host.lastLocked, isTrue);
      expect(host.lastClickThrough, isTrue);
    });
  });
}
