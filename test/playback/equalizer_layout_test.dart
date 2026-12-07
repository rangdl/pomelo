import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/application/equalizer_controller.dart';
import 'package:pomelo/features/playback/data/equalizer_backend.dart';
import 'package:pomelo/features/playback/presentation/equalizer_screen.dart';
import 'package:pomelo/shared/settings/equalizer.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _B implements EqualizerBackend {
  @override
  Future<EqualizerProbeResult> probe() async =>
      const EqualizerProbeResult.supported();
  @override
  Future<bool> apply(List<double> g) async => true;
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

  testWidgets('平板 800x1000 无溢出（横向均分）', (tester) async {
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
}
