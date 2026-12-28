/// 一次「播放完成」的事实快照。
///
/// 引擎报 `completed` 与位置兜底两条路径都会产出它。上层用它区分：
///
/// - **正常播完**：已播位置接近总时长；
/// - **流被截断**：CDN 提前关闭连接时 mpv 也会认为 EOF 到达
///   （`eof-reached`），此时已播位置远小于总时长。这种「完成」不该当作
///   播完去跳下一首，而应交给失败恢复去换链重试。
class PlaybackCompleted {
  const PlaybackCompleted({
    required this.position,
    required this.duration,
    this.viaFallback = false,
  });

  /// 本次完成时的有效播放位置。
  ///
  /// 事件路径取「最后一次推进中的位置」——mpv 在 completed 时的实时
  /// `time-pos` 可能已被清零，直接读会得到 0，从而把正常播完误判为截断。
  final Duration position;

  /// 引擎（或元信息兜底）给出的总时长；未知时为 0。
  final Duration duration;

  /// 是否由位置兜底触发（引擎的 completed 事件没有到达）。
  final bool viaFallback;

  /// 已播比例；时长未知时返回 null（调用方应视为「无法判断」）。
  double? get playedRatio {
    if (duration <= Duration.zero) return null;
    final ratio = position.inMilliseconds / duration.inMilliseconds;
    if (ratio.isNaN || ratio.isInfinite) return null;
    return ratio.clamp(0.0, 1.0);
  }

  /// 是否应当视为「提前结束」（流被截断）而非正常播完。
  ///
  /// 时长未知时一律当作正常播完——没有依据就不要拦，误伤正常播放的
  /// 代价比漏判更高（与 [docs/pitfalls.md] §15 的取舍一致）。
  bool get looksTruncated {
    final ratio = playedRatio;
    return ratio != null && ratio < kTruncatedPlayRatio;
  }
}

/// 低于该已播比例即视为「流被截断」而非正常播完。
const double kTruncatedPlayRatio = 0.8;
