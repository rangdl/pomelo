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

class _FakeBackend implements EqualizerBackend {
  bool support = true;
  int applyCount = 0;
  final List<List<double>> applied = [];

  @override
  Future<EqualizerProbeResult> probe() async => support
      ? const EqualizerProbeResult.supported()
      : const EqualizerProbeResult.unsupported('测试不支持');

  @override
  Future<EqualizerProbeResult> probeLoudness() async =>
      const EqualizerProbeResult.supported();

  @override
  Future<bool> apply(
    List<double> gains, {
    bool normalizeLoudness = false,
  }) async {
    applyCount++;
    applied.add(List<double>.from(gains));
    return true;
  }

  @override
  Future<void> clear() async {}
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeBackend backend;
  late Directory tmp;
  late SettingsStore store;

  // 注意：真实文件 IO 必须在 setUp 里完成，不能放进 testWidgets 体内。
  // testWidgets 跑在 fake async 里，await 真实 IO 的 Future 永远不会完成，
  // 表现为测试直接卡死（而不是断言失败）。
  setUp(() async {
    backend = _FakeBackend();
    tmp = await Directory.systemTemp.createTemp('pomelo_eq_screen');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    store = await SettingsStore.open();
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Widget wrap({EqualizerConfig? initial}) {
    return ProviderScope(
      overrides: [
        equalizerBackendProvider.overrideWithValue(backend),
        equalizerConfigInitializerProvider.overrideWithValue(
          initial ?? EqualizerConfig.defaults,
        ),
        settingsStoreProvider.overrideWithValue(store),
      ],
      child: const MaterialApp(home: EqualizerScreen()),
    );
  }

  testWidgets('渲染：10 个频段滑杆 + 频率标签', (tester) async {
    await tester.pumpWidget(wrap());
    await tester.pumpAndSettle();

    expect(find.byType(Slider), findsNWidgets(kEqualizerBandCount));
    // 频率标签：低频用 Hz，高频用 k。
    expect(find.text('31'), findsOneWidget);
    expect(find.text('1k'), findsOneWidget);
    expect(find.text('16k'), findsOneWidget);
  });

  testWidgets('探测成功后开关可用', (tester) async {
    await tester.pumpWidget(wrap());
    await tester.pumpAndSettle();
    final sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.onChanged, isNotNull);
    expect(find.text('启用均衡器'), findsOneWidget);
  });

  testWidgets('探测失败：开关禁用并显示提示', (tester) async {
    backend.support = false;
    await tester.pumpWidget(wrap());
    await tester.pumpAndSettle();

    final sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.onChanged, isNull);
    expect(find.textContaining('不支持均衡器'), findsOneWidget);
  });

  testWidgets('点击预设会更新滑杆并下发', (tester) async {
    await tester.pumpWidget(
      wrap(initial: const EqualizerConfig(enabled: true)),
    );
    await tester.pumpAndSettle();
    backend.applyCount = 0;

    // 预设区在频段下方，默认视口里不在首屏；ListView 懒构建，必须滚动
    // 才能让目标 widget 被创建（ensureVisible 对未构建的 widget 无效）。
    await tester.scrollUntilVisible(
      find.text('摇滚'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('摇滚'));
    await tester.pumpAndSettle();

    expect(backend.applied.last, EqualizerPreset.rock.gains);
  });

  testWidgets('开启开关后下发当前增益', (tester) async {
    await tester.pumpWidget(
      wrap(
        initial: const EqualizerConfig(
          enabled: false,
          gains: [5, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(backend.applyCount, greaterThanOrEqualTo(1));
    expect(backend.applied.last[0], 5);
  });

  testWidgets('重置按钮把增益清零', (tester) async {
    await tester.pumpWidget(
      wrap(
        initial: const EqualizerConfig(
          enabled: true,
          gains: [9, 9, 9, 9, 9, 9, 9, 9, 9, 9],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();

    expect(find.text('+9.0'), findsNothing);
    // 平坦时每行 dB 值都显示 "0"（频率标签是 31/62/… 不会与 "0" 撞）。
    expect(find.text('0'), findsNWidgets(kEqualizerBandCount));
  });

  testWidgets('总增益超过 6dB 时显示削波提示', (tester) async {
    await tester.pumpWidget(
      wrap(
        initial: const EqualizerConfig(
          enabled: true,
          gains: [10, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 削波提示紧跟频段下方，默认视口里在屏幕外，需要滚动才会被构建。
    await tester.scrollUntilVisible(
      find.textContaining('可能产生削波'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('可能产生削波'), findsOneWidget);
  });
}
