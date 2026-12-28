import 'dart:async';

import '../domain/playback_output.dart';
import '../domain/playback_target.dart';

/// 活动播放输出：本地播放时委托给本地引擎（[PlaybackOutput]），
/// 投送到远端渲染器时切到远端目标（[PlaybackTarget]）。
///
/// 所有流始终保持同一份内部广播流，切换目标时订阅源换掉、流对象不变，
/// UI 的 `StreamBuilder` 不需要重新订阅，也不会漏掉切换后的第一帧状态。
class ActivePlaybackOutput implements PlaybackOutput {
  ActivePlaybackOutput(this._local) {
    _bindLocal();
  }

  final PlaybackOutput _local;

  PlaybackTarget? _remote;
  final List<StreamSubscription<Object?>> _subs = [];

  final StreamController<Duration> _positionCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> _durationCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<bool> _playingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> _bufferingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<double> _volumeCtrl =
      StreamController<double>.broadcast();
  final StreamController<double> _speedCtrl =
      StreamController<double>.broadcast();

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = false;
  double _volume = 100;
  double _speed = 1;

  /// 远端播放时由编排层注入：停止远端并结束投送会话。
  Future<void> Function()? onRemoteStop;

  bool get hasRemote => _remote != null;

  /// 切换远端目标；传 null 切回本地。
  void bindRemote(PlaybackTarget? target) {
    _cancelSubs();
    _remote = target;
    if (target == null) {
      _bindLocal();
      return;
    }
    _position = target.position;
    _duration = target.duration;
    _playing = target.playing;
    _buffering = target.buffering;
    _volume = _local.volume;
    _speed = 1;
    _emitCurrent();
    _subs.addAll([
      target.positionStream.listen((value) {
        _position = value;
        if (!_positionCtrl.isClosed) _positionCtrl.add(value);
      }),
      target.durationStream.listen((value) {
        if (value <= Duration.zero) return;
        _duration = value;
        if (!_durationCtrl.isClosed) _durationCtrl.add(value);
      }),
      target.playingStream.listen((value) {
        _playing = value;
        if (!_playingCtrl.isClosed) _playingCtrl.add(value);
      }),
      target.bufferingStream.listen((value) {
        _buffering = value;
        if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(value);
      }),
    ]);
    if (target is RemoteVolumeControl) {
      final volumeControl = target as RemoteVolumeControl;
      unawaited(
        volumeControl
            .readVolume()
            .then((value) {
              if (value == null || !identical(_remote, target)) return;
              _volume = value.toDouble().clamp(0, 100);
              if (!_volumeCtrl.isClosed) _volumeCtrl.add(_volume);
            })
            .catchError((_) {}),
      );
    }
  }

  void _bindLocal() {
    _position = _local.position;
    _duration = _local.duration;
    _playing = _local.playing;
    _buffering = _local.buffering;
    _volume = _local.volume;
    _speed = _local.speed;
    _subs.addAll([
      _local.positionStream.listen((value) {
        _position = value;
        if (!_positionCtrl.isClosed) _positionCtrl.add(value);
      }),
      _local.durationStream.listen((value) {
        _duration = value;
        if (!_durationCtrl.isClosed) _durationCtrl.add(value);
      }),
      _local.playingStream.listen((value) {
        _playing = value;
        if (!_playingCtrl.isClosed) _playingCtrl.add(value);
      }),
      _local.bufferingStream.listen((value) {
        _buffering = value;
        if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(value);
      }),
      _local.volumeStream.listen((value) {
        _volume = value;
        if (!_volumeCtrl.isClosed) _volumeCtrl.add(value);
      }),
      _local.speedStream.listen((value) {
        _speed = value;
        if (!_speedCtrl.isClosed) _speedCtrl.add(value);
      }),
    ]);
  }

  void _emitCurrent() {
    if (!_positionCtrl.isClosed) _positionCtrl.add(_position);
    if (!_durationCtrl.isClosed) _durationCtrl.add(_duration);
    if (!_playingCtrl.isClosed) _playingCtrl.add(_playing);
    if (!_bufferingCtrl.isClosed) _bufferingCtrl.add(_buffering);
    if (!_volumeCtrl.isClosed) _volumeCtrl.add(_volume);
    if (!_speedCtrl.isClosed) _speedCtrl.add(_speed);
  }

  void _cancelSubs() {
    final subs = List<StreamSubscription<Object?>>.of(_subs);
    _subs.clear();
    for (final sub in subs) {
      unawaited(sub.cancel());
    }
  }

  void dispose() {
    _cancelSubs();
    unawaited(_positionCtrl.close());
    unawaited(_durationCtrl.close());
    unawaited(_playingCtrl.close());
    unawaited(_bufferingCtrl.close());
    unawaited(_volumeCtrl.close());
    unawaited(_speedCtrl.close());
  }

  static Stream<T> _withCurrent<T>(Stream<T> source, T Function() current) {
    return Stream<T>.multi((controller) {
      controller.add(current());
      final sub = source.listen(
        controller.add,
        onError: controller.addError,
        onDone: controller.close,
      );
      controller.onCancel = sub.cancel;
    });
  }

  @override
  Stream<Duration> get positionStream =>
      _withCurrent(_positionCtrl.stream, () => position);

  @override
  Stream<Duration> get durationStream =>
      _withCurrent(_durationCtrl.stream, () => duration);

  @override
  Stream<Duration> get effectiveDurationStream =>
      _withCurrent(_durationCtrl.stream, () => effectiveDuration);

  @override
  Stream<bool> get playingStream =>
      _withCurrent(_playingCtrl.stream, () => playing);

  @override
  Stream<bool> get bufferingStream =>
      _withCurrent(_bufferingCtrl.stream, () => buffering);

  @override
  Stream<double> get volumeStream =>
      _withCurrent(_volumeCtrl.stream, () => volume);

  @override
  Stream<double> get speedStream =>
      _withCurrent(_speedCtrl.stream, () => speed);

  @override
  bool get playing => _remote != null ? _playing : _local.playing;

  @override
  bool get buffering => _remote != null ? _buffering : _local.buffering;

  @override
  Duration get position => _remote != null ? _position : _local.position;

  @override
  Duration get duration => _remote != null ? _duration : _local.duration;

  @override
  Duration get effectiveDuration {
    if (_remote == null) return _local.effectiveDuration;
    return _duration > Duration.zero ? _duration : _local.effectiveDuration;
  }

  @override
  double get volume => _remote != null ? _volume : _local.volume;

  @override
  bool get muted => volume <= 0;

  @override
  double get speed => _remote != null ? _speed : _local.speed;

  @override
  bool get isRemote => _remote != null;

  @override
  String? get remoteName => _remote?.displayName;

  @override
  Future<void> pause() async {
    final remote = _remote;
    if (remote != null) {
      await remote.pause();
      return;
    }
    await _local.pause();
  }

  @override
  Future<void> stop() async {
    final remote = _remote;
    if (remote != null) {
      final callback = onRemoteStop;
      if (callback != null) {
        await callback();
      } else {
        await remote.stop();
        bindRemote(null);
      }
      return;
    }
    await _local.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    final remote = _remote;
    if (remote != null) {
      await remote.seek(position);
      _position = position;
      if (!_positionCtrl.isClosed) _positionCtrl.add(position);
      return;
    }
    await _local.seek(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    final remote = _remote;
    final clamped = volume.clamp(0, 100).toDouble();
    if (remote != null) {
      await remote.setVolume(clamped);
      _volume = clamped;
      if (!_volumeCtrl.isClosed) _volumeCtrl.add(clamped);
      return;
    }
    await _local.setVolume(volume);
  }

  @override
  Future<void> toggleMute() async {
    final remote = _remote;
    if (remote != null) {
      if (remote is RemoteVolumeControl) {
        final volumeControl = remote as RemoteVolumeControl;
        final muted = volume <= 0;
        final ok = await volumeControl.setMute(!muted);
        if (ok) {
          _volume = muted ? (_volume > 0 ? _volume : 100) : 0;
          if (!_volumeCtrl.isClosed) _volumeCtrl.add(_volume);
          return;
        }
      }
      await setVolume(volume <= 0 ? 100 : 0);
      return;
    }
    await _local.toggleMute();
  }

  @override
  Future<void> setSpeed(double speed) async {
    if (_remote != null) return;
    await _local.setSpeed(speed);
  }

  @override
  void updateQueueIndex(int index) {
    if (_remote != null) return;
    _local.updateQueueIndex(index);
  }
}
