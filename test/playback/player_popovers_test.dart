import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/presentation/player_popovers.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _P extends PathProviderPlatform {
  _P(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 音量 / 倍速面板的渲染回归。
///
/// 这两个面板只在桌面端播放页露出，构建时若约束不对（竖直 Slider 被压成
/// 零宽、Wrap 溢出等）会在真机上表现为「点了没反应」或黄黑条纹，而这里
/// 能直接抛出布局异常。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SettingsStore store;

  setUp(() async {
    final tmp = await Directory.systemTemp.createTemp('popovers');
    PathProviderPlatform.instance = _P(tmp.path);
    store = await SettingsStore.open();
  });

  Future<void> pumpPanel(WidgetTester tester, Widget panel) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsStoreProvider.overrideWithValue(store)],
        child: MaterialApp(
          home: Scaffold(body: Center(child: panel)),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('音量面板渲染出竖直滑块与数值', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);
    ctrl.add(50);

    await pumpPanel(
      tester,
      VolumePopover(
        source: VolumePopoverSource(
          volumeStream: ctrl.stream,
          initialVolume: 50,
          onChanged: (_) async {},
          onToggleMute: () async {},
        ),
      ),
    );

    expect(find.byType(Slider), findsOneWidget);
    expect(find.text('50'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('音量面板：拖动滑块会回调新音量', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);
    double? reported;

    await pumpPanel(
      tester,
      VolumePopover(
        source: VolumePopoverSource(
          volumeStream: ctrl.stream,
          initialVolume: 50,
          onChanged: (v) async => reported = v,
          onToggleMute: () async {},
        ),
      ),
    );

    // 竖直滑块是 RotatedBox 转出来的，向上拖应是「调大」。
    await tester.drag(find.byType(Slider), const Offset(0, -40));
    await tester.pumpAndSettle();

    expect(reported, isNotNull, reason: '拖动结束应上报新音量');
    expect(reported!, greaterThan(50), reason: '向上拖应调大音量');
  });

  testWidgets('倍速面板：默认 1.0x，档位齐全', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);

    await pumpPanel(
      tester,
      SpeedPopover(
        source: SpeedPopoverSource(
          speedStream: ctrl.stream,
          initialSpeed: 1.0,
          onChanged: (_) async {},
        ),
      ),
    );

    expect(find.text('倍速播放'), findsOneWidget);
    expect(find.text('1.0x'), findsWidgets, reason: '顶部数值与选中档位都应是 1.0x');
    // 7 个档位 + 顶部标题里的数值。
    expect(find.text('0.5x'), findsOneWidget);
    expect(find.text('3.0x'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('倍速面板：7 个档位排在同一行（不会折行）', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);

    await pumpPanel(
      tester,
      SpeedPopover(
        source: SpeedPopoverSource(
          speedStream: ctrl.stream,
          initialSpeed: 1.0,
          onChanged: (_) async {},
        ),
      ),
    );

    // 曾经用 Wrap：420 宽放不下 7 个档位，3.0x 被挤到第二行。改成 Row 等分后
    // 必须全部落在同一 y 上。容差取 1px，避免文字基线的微小差异。
    //
    // 1.0x 在顶部标题里也出现一次，所以不能用 find.text 直接定位档位——
    // 用 .last 取档位那一处（Row 在标题下方，遍历顺序在后）。
    final ys = <double>[
      for (final label in const [
        '0.5x',
        '0.75x',
        '1.25x',
        '1.5x',
        '2.0x',
        '3.0x',
      ])
        tester.getCenter(find.text(label)).dy,
      tester.getCenter(find.text('1.0x').last).dy,
    ];
    final first = ys.first;
    for (final y in ys) {
      expect(y, closeTo(first, 1.0), reason: '档位应全部在同一行');
    }
  });

  testWidgets('倍速面板：点档位按精确值回调', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);
    double? reported;

    await pumpPanel(
      tester,
      SpeedPopover(
        source: SpeedPopoverSource(
          speedStream: ctrl.stream,
          initialSpeed: 1.0,
          onChanged: (v) async => reported = v,
        ),
      ),
    );

    await tester.tap(find.text('1.5x'));
    await tester.pumpAndSettle();

    expect(reported, 1.5);
  });

  testWidgets('倍速面板：3.0x 档位可以点，引擎支持到 5x', (tester) async {
    final ctrl = StreamController<double>.broadcast();
    addTearDown(ctrl.close);
    double? reported;

    await pumpPanel(
      tester,
      SpeedPopover(
        source: SpeedPopoverSource(
          speedStream: ctrl.stream,
          initialSpeed: 1.0,
          onChanged: (v) async => reported = v,
        ),
      ),
    );

    // mpv 只要求 rate > 0，之前的 2.0x 上限是 Pomelo 自己加的 clamp，
    // 现已放宽到与面板一致的 0.1–5.0，所有档位都应可点。
    await tester.tap(find.text('3.0x'));
    await tester.pumpAndSettle();

    expect(reported, 3.0, reason: '3.0x 在 0.1–5.0 范围内，应生效');
  });
}
