import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/application/equalizer_controller.dart';
import 'package:pomelo/features/playback/data/equalizer_backend.dart';
import 'package:pomelo/shared/models/equalizer.dart';
import 'package:pomelo/shared/settings/equalizer.dart';
import 'package:pomelo/shared/settings/loudness_normalization.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

/// 记录调用的假后端。
class FakeBackend implements EqualizerBackend {
  FakeBackend({
    this.support = true,
    this.applyOk = true,
    this.loudnessSupport = true,
  });

  bool support;
  bool applyOk;
  bool loudnessSupport;

  int probeCount = 0;
  int loudnessProbeCount = 0;
  int applyCount = 0;
  int clearCount = 0;
  final List<List<double>> applied = [];
  final List<bool> appliedNormalize = [];

  @override
  Future<EqualizerProbeResult> probe() async {
    probeCount++;
    return support
        ? const EqualizerProbeResult.supported()
        : const EqualizerProbeResult.unsupported('假后端不支持');
  }

  @override
  Future<EqualizerProbeResult> probeLoudness() async {
    loudnessProbeCount++;
    return loudnessSupport
        ? const EqualizerProbeResult.supported()
        : const EqualizerProbeResult.unsupported('假后端缺 dynaudnorm');
  }

  @override
  Future<bool> apply(
    List<double> gains, {
    bool normalizeLoudness = false,
  }) async {
    applyCount++;
    applied.add(List<double>.from(gains));
    appliedNormalize.add(normalizeLoudness);
    return applyOk;
  }

  @override
  Future<void> clear() async {
    clearCount++;
  }
}

/// 用临时目录伪造的平台路径，让 SettingsStore 能在测试里真实读写。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 快速推进防抖：直接等真实时间，120ms 很短。
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 200));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeBackend backend;
  late Directory tmp;
  late SettingsStore store;

  setUp(() async {
    backend = FakeBackend();
    tmp = await Directory.systemTemp.createTemp('pomelo_equalizer');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    store = await SettingsStore.open();
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  ProviderContainer makeContainer({EqualizerConfig? initial}) {
    final container = ProviderContainer(
      overrides: [
        equalizerBackendProvider.overrideWithValue(backend),
        equalizerConfigInitializerProvider.overrideWithValue(
          initial ?? EqualizerConfig.defaults,
        ),
        settingsStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('初始状态：关闭、平坦、未探测', () {
    final c = makeContainer();
    final s = c.read(equalizerControllerProvider);
    expect(s.enabled, isFalse);
    expect(s.gains, kEqualizerFlatGains);
    expect(s.probed, isFalse);
    expect(backend.probeCount, 0);
  });

  test('ensureProbed 只探测一次', () async {
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    await ctrl.ensureProbed();
    expect(backend.probeCount, 1);
    expect(c.read(equalizerControllerProvider).supported, isTrue);
  });

  test('探测失败时记录原因，且不进行下发', () async {
    backend.support = false;
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.setEnabled(true);
    final s = c.read(equalizerControllerProvider);
    expect(s.supported, isFalse);
    expect(s.probeReason, isNotNull);
    expect(backend.applyCount, 0);
  });

  test('打开开关：探测后立即下发一次真实增益', () async {
    backend.support = true;
    final c = makeContainer(
      initial: const EqualizerConfig(
        enabled: false,
        gains: [6, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      ),
    );
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.setEnabled(true);
    expect(backend.probeCount, 1);
    expect(backend.applyCount, greaterThanOrEqualTo(1));
    expect(backend.applied.last[0], 6);
  });

  test('关闭开关清除滤镜，不应用空增益', () async {
    final c = makeContainer(
      initial: const EqualizerConfig(
        enabled: true,
        gains: [3, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      ),
    );
    final ctrl = c.read(equalizerControllerProvider.notifier);
    // 必须先探测：关闭路径也走 _push，而 _push 在未探测时会直接返回。
    // 真实使用中开关能打开就说明探测过（setEnabled(true) 内部会探测）。
    await ctrl.ensureProbed();
    backend.clearCount = 0;
    await ctrl.setEnabled(false);
    // 关闭后滤镜链应为空。走的是 _push（不是直接 clear），因为响度归一
    // 可能还开着、与均衡器共用同一条 af 链。
    expect(backend.clearCount, 1);
  });

  test('applyPreset 更新增益与预设，并下发', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    backend.applyCount = 0;
    await ctrl.applyPreset(EqualizerPreset.rock);
    final s = c.read(equalizerControllerProvider);
    expect(s.preset, EqualizerPreset.rock);
    expect(s.gains, EqualizerPreset.rock.gains);
    expect(backend.applyCount, 1);
  });

  test('拖动中（immediate=false）不逐帧下发，松手后只下发一次', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    backend.applyCount = 0;

    for (var i = 1; i <= 20; i++) {
      await ctrl.setGain(0, i * 0.5);
    }
    // 防抖期内不应有下发。
    expect(backend.applyCount, 0);

    await _settle();
    // 防抖结束后只下发一次（最后一帧的值）。
    expect(backend.applyCount, 1);
    expect(backend.applied.last[0], 10.0);
  });

  test('松手（immediate=true）立即下发', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    backend.applyCount = 0;
    await ctrl.setGain(2, 4, immediate: true);
    expect(backend.applyCount, 1);
  });

  test('相同 af 不重复下发（避免重建滤波图爆音）', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    backend.applyCount = 0;
    await ctrl.setGain(0, 3, immediate: true);
    expect(backend.applyCount, 1);
    // 值没变，再设一次同样的值不应再下发。
    await ctrl.setGain(0, 3, immediate: true);
    expect(backend.applyCount, 1);
  });

  test('手拖后不再匹配任何预设时，preset 变为 null（自定义）', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.applyPreset(EqualizerPreset.rock);
    await ctrl.setGain(0, 12, immediate: true);
    expect(c.read(equalizerControllerProvider).preset, isNull);
  });

  test('拖回预设值能重新匹配上', () async {
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.applyPreset(EqualizerPreset.rock);
    await ctrl.setGain(0, 12, immediate: true);
    expect(c.read(equalizerControllerProvider).preset, isNull);
    await ctrl.setGain(0, EqualizerPreset.rock.gains[0], immediate: true);
    expect(c.read(equalizerControllerProvider).preset, EqualizerPreset.rock);
  });

  test('reset 回到平坦', () async {
    final c = makeContainer(
      initial: const EqualizerConfig(
        enabled: true,
        gains: [9, 9, 9, 9, 9, 9, 9, 9, 9, 9],
      ),
    );
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    await ctrl.reset();
    final s = c.read(equalizerControllerProvider);
    expect(s.gains, kEqualizerFlatGains);
    expect(s.preset, EqualizerPreset.flat);
  });

  test('下发失败时置 applyFailed，成功后可清除', () async {
    backend.applyOk = false;
    final c = makeContainer(initial: const EqualizerConfig(enabled: true));
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    await ctrl.setGain(0, 3, immediate: true);
    expect(c.read(equalizerControllerProvider).applyFailed, isTrue);

    backend.applyOk = true;
    await ctrl.setGain(1, 3, immediate: true);
    expect(c.read(equalizerControllerProvider).applyFailed, isFalse);
  });

  test('未打开开关时，拖动只改状态不下发', () async {
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureProbed();
    backend.applyCount = 0;
    await ctrl.setGain(0, 5, immediate: true);
    expect(backend.applyCount, 0);
    expect(c.read(equalizerControllerProvider).gains[0], 5);
  });

  test('启动时若 enabled=true，reapply 会重新下发', () async {
    final c = makeContainer(
      initial: const EqualizerConfig(
        enabled: true,
        gains: [4, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      ),
    );
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.reapplyAfterPlayerReady();
    expect(backend.applyCount, 1);
    expect(backend.applied.single[0], 4);
  });

  test('启动时 enabled=false，reapply 不下发', () async {
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.reapplyAfterPlayerReady();
    expect(backend.probeCount, 0);
    expect(backend.applyCount, 0);
  });

  test('响度归一探测：只探一次，结果记在状态里', () async {
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureLoudnessProbed();
    await ctrl.ensureLoudnessProbed();
    final s = c.read(equalizerControllerProvider);
    expect(backend.loudnessProbeCount, 1);
    expect(s.loudnessProbed, isTrue);
    expect(s.loudnessSupported, isTrue);
    // 单独探响度不应顺带探均衡器。
    expect(backend.probeCount, 0);
  });

  test('dynaudnorm 不可用：记录原因，并关掉已保存的开启状态', () async {
    backend.loudnessSupport = false;
    final c = makeContainer();
    // 模拟「设置已落盘为开启」（旧版本 / 别的设备写进去的）。
    await c.read(loudnessNormalizationProvider.notifier).set(true);
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.ensureLoudnessProbed();
    final s = c.read(equalizerControllerProvider);
    expect(s.loudnessSupported, isFalse);
    expect(s.loudnessProbeReason, isNotNull);
    expect(c.read(loudnessNormalizationProvider), isFalse);
  });

  test('dynaudnorm 不可用时即使开关被设为开启，也不拼进滤镜链', () async {
    backend.loudnessSupport = false;
    final c = makeContainer(
      initial: const EqualizerConfig(
        enabled: true,
        gains: [3, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      ),
    );
    // 模拟「设置已落盘为开启」（旧版本 / 别的设备写进去的）。
    await c.read(loudnessNormalizationProvider.notifier).set(true);
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await ctrl.onLoudnessChanged();
    expect(backend.appliedNormalize, isNotEmpty);
    expect(backend.appliedNormalize.last, isFalse);
  });

  test('dynaudnorm 可用时，开启响度归一后下发带响度归一', () async {
    final c = makeContainer();
    final ctrl = c.read(equalizerControllerProvider.notifier);
    await c.read(loudnessNormalizationProvider.notifier).set(true);
    await ctrl.onLoudnessChanged();
    expect(backend.appliedNormalize.last, isTrue);
  });
}
