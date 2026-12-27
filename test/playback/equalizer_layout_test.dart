import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/application/equalizer_controller.dart';
import 'package:pomelo/features/playback/data/equalizer_backend.dart';
import 'package:pomelo/shared/models/equalizer.dart';
import 'package:pomelo/features/playback/presentation/equalizer_screen.dart';
import 'package:pomelo/shared/settings/equalizer.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _B implements EqualizerBackend {
  @override
  Future<EqualizerProbeResult> probe() async =>
      const EqualizerProbeResult.supported();
  @override
  Future<EqualizerProbeResult> probeLoudness() async =>
      const EqualizerProbeResult.supported();
  @override
  Future<bool> apply(List<double> g, {bool normalizeLoudness = false}) async =>
      true;
  @override
  Future<void> clear() async {}
}

class _P extends PathProviderPlatform {
  _P(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SettingsStore store;
  setUp(() async {
    final tmp = await Directory.systemTemp.createTemp('layout');
    PathProviderPlatform.instance = _P(tmp.path);
    store = await SettingsStore.open();
  });

  Future<void> pumpAt(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          equalizerBackendProvider.overrideWithValue(_B()),
          equalizerConfigInitializerProvider.overrideWithValue(
            const EqualizerConfig(
              enabled: true,
              gains: [3, 2, 1, 0, -1, -2, 0, 1, 2, 3],
            ),
          ),
          settingsStoreProvider.overrideWithValue(store),
        ],
        child: const MaterialApp(home: EqualizerScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('手机竖屏 360x800 无溢出', (tester) async {
    await pumpAt(tester, const Size(360, 800));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机竖屏 320x640 无溢出', (tester) async {
    await pumpAt(tester, const Size(320, 640));
    expect(tester.takeException(), isNull);
  });

  testWidgets('平板 800x1000 无溢出', (tester) async {
    await pumpAt(tester, const Size(800, 1000));
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面 1280x800 无溢出', (tester) async {
    await pumpAt(tester, const Size(1280, 800));
    expect(tester.takeException(), isNull);
  });

  testWidgets('矮窗口 360x420（横屏手机）不溢出', (tester) async {
    await pumpAt(tester, const Size(360, 420));
    expect(tester.takeException(), isNull);
  });

  // 频段是横向滑杆、每段一行：10 条滑杆应当自上而下排列，
  // 宽度足够拖动（不是被压成细条），且全部落在屏幕内。
  testWidgets('320 屏下 10 段横向滑杆逐行排列且不溢出', (tester) async {
    await pumpAt(tester, const Size(320, 640));
    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(10));

    final rects = [for (var i = 0; i < 10; i++) tester.getRect(sliders.at(i))];
    for (var i = 0; i < 10; i++) {
      final r = rects[i];
      expect(r.left, greaterThanOrEqualTo(-0.5), reason: '第 $i 段超出左边界');
      expect(r.right, lessThanOrEqualTo(320.5), reason: '第 $i 段超出右边界');
      // 横向滑杆应当明显比高长，否则说明又被转成竖向/压窄了。
      expect(
        r.width,
        greaterThan(r.height * 2),
        reason: '第 $i 段不是横向滑杆（宽 ${r.width} 高 ${r.height}）',
      );
    }
    // 相邻两段应上下排列（y 递增），而不是并排在同一行。
    for (var i = 1; i < 10; i++) {
      expect(
        rects[i].top,
        greaterThan(rects[i - 1].top),
        reason: '第 $i 段没有排在上一段下方',
      );
    }
  });

  testWidgets('预设是网格布局，且不横向滚动', (tester) async {
    await pumpAt(tester, const Size(360, 800));
    expect(find.byType(GridView), findsOneWidget);
    // 预设区在频段下方，需要滚动才会被构建。
    await tester.scrollUntilVisible(
      find.text(EqualizerPreset.values.first.label),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    for (final p in EqualizerPreset.values) {
      expect(find.text(p.label), findsOneWidget, reason: p.name);
    }
    expect(
      find.byWidgetPredicate(
        (w) => w is ListView && w.scrollDirection == Axis.horizontal,
      ),
      findsNothing,
    );
  });
}
