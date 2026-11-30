/// duck（系统闪避）音量状态机。
///
/// 抽成纯逻辑类便于单测：系统在导航播报/来电提示时会要求「降低其它 App 音量」，
/// 我们把当前音量记录为 [_preDuckVolume] 并乘以 [duckRatio]；打断结束时还原。
///
/// 关键点：
/// - 连续 duck 不重复叠乘（记录的是**第一次** duck 前的音量）；
/// - 用户若在 duck 期间手动调过音量/静音，作废记录，不在结束时把用户的新
///   音量顶回去；
/// - 还原时只在当前音量确实低于记录值时才写回，避免覆盖用户的其它调整。
class DuckVolumeController {
  DuckVolumeController({this.duckRatio = 0.3});

  final double duckRatio;

  double? _preDuckVolume;

  /// 当前是否处于 duck 降音态。
  bool get isDucked => _preDuckVolume != null;

  /// duck 开始：返回应该设置的音量（当前音量 × [duckRatio]）。
  ///
  /// [currentVolume] 是此刻引擎音量。
  double onDuckStart(double currentVolume) {
    _preDuckVolume ??= currentVolume;
    return _preDuckVolume! * duckRatio;
  }

  /// 打断结束：返回应该还原到的音量；不需要还原时返回 null。
  ///
  /// [currentVolume] 是此刻引擎音量（可能已被用户手动改动）。
  double? onDuckEnd(double currentVolume) {
    final restore = _preDuckVolume;
    if (restore == null) return null;
    _preDuckVolume = null;
    if (currentVolume < restore) return restore;
    return null;
  }

  /// 用户主动调音量/静音时调用：作废 duck 记录，避免打断结束时反向覆盖。
  void onUserVolumeChange() => _preDuckVolume = null;
}
