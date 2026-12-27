import 'package:media_kit/media_kit.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/equalizer.dart';
import 'audio_filter_probe.dart';

export 'audio_filter_probe.dart';

/// 把「一组增益」下发到 mpv 的 `af` 属性。
///
/// 抽象成接口是为了让上层控制器可单测：真机验证不了的部分（mpv 属性读写）
/// 不进入单测，单测用假实现覆盖状态机与防抖逻辑。
abstract interface class EqualizerBackend {
  /// 探测当前平台是否支持均衡器（`equalizer` 滤镜）。
  /// 实现必须无副作用（探测后恢复原状）。
  Future<EqualizerProbeResult> probe();

  /// 探测当前平台是否支持响度归一（`dynaudnorm` 滤镜）。
  ///
  /// 与 [probe] 分开探测：两个滤镜来自不同的 ffmpeg 模块，libmpv 的精简
  /// 构建可能带其中一个而不带另一个。实现同样必须无副作用。
  Future<EqualizerProbeResult> probeLoudness();

  /// 下发增益。返回 true 表示写入后读回校验通过。
  ///
  /// [normalizeLoudness] 为响度归一开关。两者共用同一条 `af` 链——
  /// 由 [buildAudioFilter] 统一拼接，不能各自覆盖（见该函数注释）。
  ///
  /// [gains] 全平坦且 [normalizeLoudness] 为 false 时清除滤镜链。
  Future<bool> apply(List<double> gains, {bool normalizeLoudness = false});

  /// 清除滤镜链（关闭均衡器时调用）。
  Future<void> clear();
}

/// 基于 media_kit（libmpv）的实现。
///
/// 已知限制与设计取舍见 [probe] 与 [apply] 的注释。
class MpvEqualizerBackend implements EqualizerBackend {
  MpvEqualizerBackend(this._player);

  final Player _player;

  /// 只有原生后端能读写 mpv 属性；Web 后端直接判为不支持。
  NativePlayer? get _native {
    final p = _player.platform;
    return p is NativePlayer ? p : null;
  }

  /// 上一次成功写入的 af 值，探测时用于恢复。
  String? _lastApplied;

  @override
  Future<EqualizerProbeResult> probe() async {
    // 探针使用一个几乎不可闻的增益，避免探测瞬间被听出来。
    // 用 1kHz 是因为它必然存在于所有 10 段配置里。
    return _probeFilter(
      probeAf: 'lavfi=[equalizer=f=1000:t=q:w=1:g=0.1]',
      missingReason: '播放内核未编译均衡器滤镜，或该平台不支持',
      logMessage: '均衡器探测：写入后读回未变化',
    );
  }

  @override
  Future<EqualizerProbeResult> probeLoudness() async {
    // 探针直接用真实的 dynaudnorm 参数：参数本身合法，缺滤镜时写入不生效。
    return _probeFilter(
      probeAf: 'lavfi=[$kLoudnessNormFilter]',
      missingReason: '播放内核未编译响度归一滤镜（dynaudnorm），或该平台不支持',
      logMessage: '响度归一探测：写入后读回未变化',
    );
  }

  Future<EqualizerProbeResult> _probeFilter({
    required String probeAf,
    required String missingReason,
    required String logMessage,
  }) async {
    final native = _native;
    if (native == null) {
      return const EqualizerProbeResult.unsupported('当前平台不是 libmpv 后端');
    }

    var before = '';
    final result = await probeAudioFilter(
      readAf: () async {
        final value = await native.getProperty('af');
        before = value;
        return value;
      },
      writeAf: (af) => native.setProperty('af', af),
      probeAf: probeAf,
      missingReason: missingReason,
      onReadBackUnchanged: (b, after) {
        // 诊断线索：libmpv 缺少对应滤镜时会打这条日志。
        AppLogger.instance.debug(
          LogModule.playback,
          logMessage,
          fields: {'before': elide(b, max: 80), 'after': elide(after, max: 80)},
        );
      },
    );
    // 探测的 finally 已把 af 恢复成 before（恢复失败也不影响结论）。
    _lastApplied = before;
    return result;
  }

  @override
  Future<bool> apply(
    List<double> gains, {
    bool normalizeLoudness = false,
  }) async {
    final native = _native;
    if (native == null) return false;

    final af = buildAudioFilter(gains, normalizeLoudness: normalizeLoudness);
    try {
      await native.setProperty('af', af);
      // 写后读回校验：media_kit 的 setProperty 丢弃了 mpv 的错误码
      // （real.dart 中直接调 mpv_set_property_string 且不检查返回值），
      // 所以「没抛异常」不等于「写成功了」。
      final after = await native.getProperty('af');
      // 空串表示清除滤镜链；此时 mpv 读回可能为空或旧值的规范化形式。
      // 这里只校验「非空写入」的场景。
      final ok = af.isEmpty || after.isNotEmpty;
      if (ok) _lastApplied = af;
      return ok;
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '均衡器下发失败',
        fields: {'kind': describeError(e), 'af': elide(af, max: 80)},
        exception: e,
      );
      return false;
    }
  }

  @override
  Future<void> clear() async {
    final native = _native;
    if (native == null) return;
    try {
      await native.setProperty('af', '');
      _lastApplied = '';
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '清除均衡器滤镜失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 上一次成功写入的 af（诊断用）。
  String? get lastApplied => _lastApplied;
}
