import '../../domain/playback_completed.dart';
import '../../domain/playback_target.dart';

/// 本地播放目标：把 [LocalPlaybackEngine]（生产环境是 `AudioPlayerService`）
/// 适配成统一的 [PlaybackTarget]。
///
/// 只做委托与状态映射，不持有队列、不做切歌、不参与取链。
class LocalEngineTarget implements PlaybackTarget {
  LocalEngineTarget(this._engine);

  final LocalPlaybackEngine _engine;

  @override
  String get targetId => 'local';

  @override
  String get displayName => '本机';

  @override
  bool get isRemote => false;

  @override
  Stream<Duration> get positionStream => _engine.positionStream;

  @override
  Stream<Duration> get durationStream => _engine.durationStream;

  @override
  Stream<bool> get playingStream => _engine.playingStream;

  @override
  Stream<bool> get bufferingStream => _engine.bufferingStream;

  @override
  Stream<PlaybackCompleted> get completedStream =>
      _engine.playbackCompletedStream;

  @override
  Stream<void> get advancedStream => _engine.advancedStream;

  @override
  bool get playing => _engine.playing;

  @override
  bool get buffering => _engine.buffering;

  @override
  Duration get position => _engine.position;

  @override
  Duration get duration => _engine.duration;

  @override
  Future<void> open(PlaybackMedia media) {
    return _engine.open(
      media.url,
      headers: media.headers,
      meta: media.toMeta(),
      start: media.start,
      end: media.end,
    );
  }

  @override
  Future<void> play() => _engine.play();

  @override
  Future<void> pause() => _engine.pause();

  @override
  Future<void> stop() => _engine.stop();

  @override
  Future<void> seek(Duration position) => _engine.seek(position);

  @override
  Future<void> setVolume(double volume) => _engine.setVolume(volume);

  /// 底层引擎实例由应用共享，目标自身不释放它。
  @override
  Future<void> dispose() async {}
}
