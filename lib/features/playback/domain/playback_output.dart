/// 播放输出抽象：UI 只认识这一组状态与控制，不关心背后是本地引擎
/// （mpv）还是远端 DLNA 渲染器。
///
/// `AudioPlayerService` 与 `ActivePlaybackOutput` 都实现它；播放页、迷你栏、
/// 快捷键、持久化与统计统一从 `playbackOutputProvider` 取。
abstract interface class PlaybackOutput {
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<Duration> get effectiveDurationStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<double> get volumeStream;
  Stream<double> get speedStream;

  bool get playing;
  bool get buffering;
  Duration get position;
  Duration get duration;
  Duration get effectiveDuration;
  double get volume;
  bool get muted;
  double get speed;

  /// 当前是否在远端设备上播放。
  bool get isRemote;

  /// 远端设备名称；本地播放时为 null。
  String? get remoteName;

  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> toggleMute();
  Future<void> setSpeed(double speed);
  void updateQueueIndex(int index);
}
