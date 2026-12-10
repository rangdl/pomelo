/// 播放进度闸门：位置兜底与回退抑制。
///
/// 抽成纯逻辑类便于单测。它回答两个问题：
///
/// 1. **位置兜底**：`completed` 事件偶发不触发（media_kit 在 Windows / seek
///    边界上有先例），表现为「播完不自动续播」。当位置已经到达曲尾却始终
///    等不到事件时，由这里判一次「该结束了」。
/// 2. **回退抑制**：刷新链接 / 换源后会 seek 回原位置，而 `open()` 会让位置
///    从 0 重新计数。这个窗口内的采样若被发布，进度条会闪回 0:00、歌词会
///    滚回开头。这里在「已请求 seek 到 target」之后丢弃小于 target 的采样，
///    直到位置真正追上（或超时放行，避免永久卡死）。
///
/// 设计取舍：
/// - 兜底判定**只在播放中**生效，且每个曲目只触发一次（`_completionFired`）；
/// - 兜底阈值留 500ms 余量：mpv 的最后一次 `time-pos` 常常停在
///   `duration - 少量毫秒`，等它严格等于 duration 会永远等不到；
/// - 回退抑制有超时（默认 12 秒）：seek 失败时宁可让进度条闪一下，
///   也不能让位置永久冻结。
class PlaybackProgressGate {
  PlaybackProgressGate({
    this.completionTolerance = const Duration(milliseconds: 500),
    this.rewindTimeout = const Duration(seconds: 12),
  });

  /// 位置距曲尾小于该值即视为「已到结尾」（兜底触发完成）。
  final Duration completionTolerance;

  /// 回退抑制的最长持续时间；超时后不再拦截，避免 seek 失败导致位置冻结。
  final Duration rewindTimeout;

  /// 本曲是否已经触发过兜底完成。换曲（[beginTrack]）时复位。
  bool _completionFired = false;

  /// 回退抑制的下限；null 表示未开启。
  Duration? _rewindFloor;

  /// 回退抑制的截止时间。
  DateTime? _rewindDeadline;

  /// 开始一首新曲：复位所有状态。
  void beginTrack() {
    _completionFired = false;
    _rewindFloor = null;
    _rewindDeadline = null;
  }

  /// 是否已经触发过兜底完成（同一曲不重复触发）。
  bool get completionFired => _completionFired;

  /// 是否处于回退抑制窗口内。
  bool get isSuppressingRewind =>
      _rewindFloor != null &&
      _rewindDeadline != null &&
      DateTime.now().isBefore(_rewindDeadline!);

  /// 标记「即将 seek 到 [target]」：之后的采样若小于 target 视为装载期假回退。
  ///
  /// [target] 为零或负数时不开启——那表示确实要从头开始播。
  void expectSeekTo(Duration target, {DateTime? now}) {
    if (target <= Duration.zero) {
      clearRewindSuppression();
      return;
    }
    final at = now ?? DateTime.now();
    _rewindFloor = target;
    _rewindDeadline = at.add(rewindTimeout);
  }

  /// 解除回退抑制（位置已追上，或上层决定不再等待）。
  void clearRewindSuppression() {
    _rewindFloor = null;
    _rewindDeadline = null;
  }

  /// 判断一次位置采样是否应当被**丢弃**（装载期的假回退）。
  ///
  /// 位置追上或超过下限时自动解除抑制并放行；超过 [rewindTimeout] 后也放行。
  bool shouldSuppressRewind(Duration position, {DateTime? now}) {
    final floor = _rewindFloor;
    final deadline = _rewindDeadline;
    if (floor == null || deadline == null) return false;
    final at = now ?? DateTime.now();
    if (at.isAfter(deadline)) {
      // 超时：不再拦，让 UI 至少能看到真实进度。
      clearRewindSuppression();
      return false;
    }
    if (position >= floor) {
      clearRewindSuppression();
      return false;
    }
    return true;
  }

  /// 是否应当由位置兜底触发一次「播放完成」。
  ///
  /// 条件（全部满足才触发）：
  /// - 正在播放（暂停在曲尾不应该自动切歌）；
  /// - 时长已知且为正；
  /// - 位置已到达 `duration - completionTolerance`；
  /// - 本曲尚未触发过。
  ///
  /// 返回 true 后本曲不会再触发第二次，直到 [beginTrack] 被调用。
  bool shouldFireCompletion({
    required bool playing,
    required Duration position,
    required Duration duration,
    bool engineReportedCompleted = false,
  }) {
    if (_completionFired) return false;
    if (!playing) return false;
    // 引擎已经自己报了 completed：交给事件路径处理，兜底不要重复触发。
    if (engineReportedCompleted) return false;
    if (duration <= Duration.zero) return false;
    if (position <= Duration.zero) return false;
    if (position < duration - completionTolerance) return false;
    _completionFired = true;
    return true;
  }
}
