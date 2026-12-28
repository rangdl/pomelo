import '../../../shared/logging/app_logger.dart';

/// 均衡器 / 响度归一这类 mpv 音频滤镜的可用性探测结果。
enum EqualizerSupport {
  /// 尚未探测。
  unknown,

  /// 当前播放内核支持该滤镜。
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

/// 探测 mpv 的 `af` 滤镜是否可用。
///
/// 做法与均衡器历史实现一致：先读原值 → 写入一条几乎不可闻的探针 →
/// 读回校验（写失败时 mpv 保持原值）→ **无论成败都恢复原值**（探测不能
/// 改变听感）。
///
/// 抽成纯函数是为了可单测：真机 mpv 的属性读写进不了单测，但「写入后读回
/// 未变化判为不支持」「异常也要恢复原状」这些判据可以完整覆盖。
///
/// [probeAf] 是探针滤镜链（必须是合法的 `lavfi=[...]` 形式）；
/// [missingReason] 是「写入未生效」时给用户看的原因；
/// [onReadBackUnchanged] 在「写入后读回未变化」时回调，供调用方打诊断日志。
Future<EqualizerProbeResult> probeAudioFilter({
  required Future<String> Function() readAf,
  required Future<void> Function(String af) writeAf,
  required String probeAf,
  required String missingReason,
  void Function(String before, String after)? onReadBackUnchanged,
}) async {
  final String before;
  try {
    before = await readAf();
  } catch (e) {
    return EqualizerProbeResult.unsupported('读取音频滤镜失败：${describeError(e)}');
  }

  try {
    await writeAf(probeAf);
    final after = await readAf();
    // mpv 会把 af 规范化成自己的表示，不能直接字符串相等。判据是
    // 「读回来非空，且已经不是原来的值」——写失败时 af 保持原值。
    final wrote = after.isNotEmpty && after != before;
    if (!wrote) {
      onReadBackUnchanged?.call(before, after);
      return EqualizerProbeResult.unsupported(missingReason);
    }
    return const EqualizerProbeResult.supported();
  } catch (e) {
    return EqualizerProbeResult.unsupported('写入音频滤镜失败：${describeError(e)}');
  } finally {
    // 无论成败都尽量把 af 恢复原状：探测本身不能改变听感。
    try {
      await writeAf(before);
    } catch (_) {
      // 恢复失败也不该让探测结果变成异常。
    }
  }
}
