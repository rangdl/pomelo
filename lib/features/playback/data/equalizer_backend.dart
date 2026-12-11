import 'package:media_kit/media_kit.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/equalizer.dart';

/// 均衡器可用性探测结果。
enum EqualizerSupport {
  /// 尚未探测。
  unknown,

  /// 当前播放内核支持均衡器。
  supported,

  /// 当前播放内核不支持（滤镜缺失、平台后端不是 libmpv 等）。
  unsupported,
}

/// 探测失败的原因，用于设置页提示与日志。
class EqualizerProbeResult {
  const EqualizerProbeResult(this.support, {this.reason});

  const EqualizerProbeResult.supported() : this(EqualizerSupport.supported);

  const EqualizerProbeResult.unsupported(String reason)
    : this(EqualizerSupport.unsupported, reason: reason);

  final EqualizerSupport support;
  final String? reason;

  bool get isSupported => support == EqualizerSupport.supported;
}

/// 把「一组增益」下发到 mpv 的 `af` 属性。
///
/// 抽象成接口是为了让上层控制器可单测：真机验证不了的部分（mpv 属性读写）
/// 不进入单测，单测用假实现覆盖状态机与防抖逻辑。
abstract interface class EqualizerBackend {
  /// 探测当前平台是否支持。实现必须无副作用（探测后恢复原状）。
  Future<EqualizerProbeResult> probe();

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
    final native = _native;
    if (native == null) {
      return const EqualizerProbeResult.unsupported('当前平台不是 libmpv 后端');
    }

    final String before;
    try {
      before = await native.getProperty('af');
    } catch (e) {
      return EqualizerProbeResult.unsupported('读取音频滤镜失败：${describeError(e)}');
    }

    // 探针使用一个几乎不可闻的增益，避免探测瞬间被听出来。
    // 用 1kHz 是因为它必然存在于所有 10 段配置里。
    const probeAf = 'lavfi=[equalizer=f=1000:t=q:w=1:g=0.1]';

    try {
      await native.setProperty('af', probeAf);
      final after = await native.getProperty('af');
      // mpv 会把 af 规范化成自己的表示，不能直接字符串相等。判据是
      // 「读回来非空，且已经不是原来的值」——写失败时 af 保持原值。
      final wrote = after.isNotEmpty && after != before;
      if (!wrote) {
        // 诊断线索：libmpv 缺少 equalizer 滤镜时会打这条日志。
        AppLogger.instance.debug(
          LogModule.playback,
          '均衡器探测：写入后读回未变化',
          fields: {
            'before': elide(before, max: 80),
            'after': elide(after, max: 80),
          },
        );
        return const EqualizerProbeResult.unsupported('播放内核未编译均衡器滤镜，或该平台不支持');
      }
      _lastApplied = probeAf;
      return const EqualizerProbeResult.supported();
    } catch (e) {
      return EqualizerProbeResult.unsupported('写入音频滤镜失败：${describeError(e)}');
    } finally {
      // 无论成败都尽量把 af 恢复原状：探测本身不能改变听感。
      try {
        await native.setProperty('af', before);
        _lastApplied = before;
      } catch (_) {
        // 恢复失败也不该让探测结果变成异常。
      }
    }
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
