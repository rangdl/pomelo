/// 取链总预算：跨插件兜底是串行循环，单次调用最长 45s，
/// 最坏情况 45s × N 会让用户干等数分钟。
///
/// 这里只做一件事：**每轮迭代前问一句「还有时间吗」**，没有就停。
/// 不给单次调用另加超时——那需要在插件运行时里再穿一层 deadline，
/// 而超时并不会真正取消 isolate 里的调用，收益有限（用户选定的 B 方案）。
///
/// 纯逻辑、不依赖 Flutter，便于单测。
class ResolveBudget {
  ResolveBudget({required this.total, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  /// 整条兜底链允许消耗的总时长。
  final Duration total;

  final DateTime Function() _clock;
  DateTime? _startedAt;

  /// 预算是否已开始计时。
  bool get started => _startedAt != null;

  /// 开始计时。重复调用**不会重置**起点——否则每次迭代都续命，预算形同虚设。
  void start() => _startedAt ??= _clock();

  /// 剩余时间；未开始计时时等于 [total]。
  Duration get remaining {
    final start = _startedAt;
    if (start == null) return total;
    final left = total - _clock().difference(start);
    return left.isNegative ? Duration.zero : left;
  }

  /// 预算是否已耗尽。
  bool get exhausted => started && remaining <= Duration.zero;

  /// 还能否继续下一轮。
  bool get canContinue => !exhausted;

  /// 已消耗的时间。
  Duration get elapsed => total - remaining;
}

/// 预算耗尽。单独成类型，便于上层区分「真的取不到链」与「等太久了」，
/// 也便于测试断言。
class ResolveBudgetExhausted implements Exception {
  const ResolveBudgetExhausted(this.total, {this.attempts = 0});

  /// 被耗尽的预算时长。
  final Duration total;

  /// 预算内已经尝试过的候选数。
  final int attempts;

  @override
  String toString() =>
      'ResolveBudgetExhausted(总预算 ${total.inSeconds}s，已尝试 $attempts 个候选)';
}
