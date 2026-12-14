/// 播放游标的位置采样器。
///
/// 只做一件事：判断位置流里来的一个 `Duration` 该不该记进游标。
///
/// 要防的两个问题：
/// 1. **切歌瞬间在途的旧曲位置**：mpv 的 `time-pos` 约 1s 一条，切歌前
///    发出的那条可能在切歌后才到达。若照单全收，它会被连同**新曲的索引**
///    一起写进游标，重启后就从旧曲的进度开始播新曲。
/// 2. **重复值**：位置流可能连续给出同一个值，没必要触发写盘。
class PlaybackPositionSampler {
  Duration? _last;

  /// 切歌后等待新曲的第一个位置事件。
  bool _awaitingFresh = false;

  /// 最后一次被采纳的位置。
  Duration? get last => _last;

  /// 切歌：清掉旧位置，并丢弃下一条位置事件。
  void onTrackChanged() {
    _last = null;
    _awaitingFresh = true;
  }

  /// 收到一条位置事件，返回它是否应被采纳（调用方据此决定要不要写盘）。
  ///
  /// 负值、与上次相同、以及切歌后的第一条，都不采纳。
  bool accept(Duration position) {
    if (position < Duration.zero) return false;
    if (_awaitingFresh) {
      // 这一条可能是旧曲的尾巴：丢弃，并解除等待。
      // 代价是第一条新曲位置被跳过；紧接着的下一条（约 1s 后）会正常
      // 采纳，而 writeCursor 另有 `player.displayPosition` 兜底，
      // 不会因为这一跳而把位置写丢。
      _awaitingFresh = false;
      return false;
    }
    if (position == _last) return false;
    _last = position;
    return true;
  }
}
