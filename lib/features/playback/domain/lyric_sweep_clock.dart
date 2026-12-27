/// 扫光位置的本地时钟。
///
/// 位置事件频率远低于帧率（mpv 的 `time-pos` 约 1s 一条，DLNA 投送是 1s
/// 轮询）。光带若完全跟着事件走，一秒钟只动一下，看起来就是一顿一顿的。
/// 这个类负责在两次事件之间按帧推算 `基准位置 + 经过时间`，位置事件只用来
/// 校准基准：
/// - 暂停 / 缓冲时 [stop]，冻结在当前位置，恢复时从冻结处继续；
/// - seek / 换行等大跳（超出 [syncTolerance]）重置基准；
/// - 小幅延迟（事件比本地时钟略晚）忽略，避免每个事件到达时回拨抖动。
class LyricSweepClock {
  LyricSweepClock({this.syncTolerance = const Duration(milliseconds: 200)});

  /// 允许忽略的位置事件偏差；超过则视为 seek / 换行并重置基准。
  final Duration syncTolerance;

  Duration _base = Duration.zero;
  Duration _baseElapsed = Duration.zero;
  Duration _elapsed = Duration.zero;
  bool _running = false;

  /// 是否正在按帧推进。
  bool get running => _running;

  /// 当前推算位置。
  Duration get position {
    if (!_running) return _base;
    final pos = _base + (_elapsed - _baseElapsed);
    return pos.isNegative ? Duration.zero : pos;
  }

  /// 开始推进（暂停后恢复）：以当前显示位置为新基准，Ticker 的 elapsed 归零。
  void start() {
    if (_running) return;
    _base = position;
    _baseElapsed = Duration.zero;
    _elapsed = Duration.zero;
    _running = true;
  }

  /// 停止推进（暂停 / 缓冲）：冻结在当前位置。
  void stop() {
    if (!_running) return;
    _base = position;
    _baseElapsed = Duration.zero;
    _elapsed = Duration.zero;
    _running = false;
  }

  /// 每帧推进；[elapsed] 是 Ticker 自 [start] 以来的经过时间。
  void tick(Duration elapsed) {
    if (!_running) return;
    _elapsed = elapsed;
  }

  /// 用一条位置事件校准基准。
  void sync(Duration position) {
    if (position < Duration.zero) return;
    final predicted = this.position;
    final diff = position - predicted;
    if (_running && diff.abs() <= syncTolerance) return;
    _base = position;
    _baseElapsed = _running ? _elapsed : Duration.zero;
  }
}
