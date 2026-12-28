part of '../audio_player_service.dart';

/// 播放控制：open/play/pause/stop/seek、音量/静音/倍速、释放资源。
extension PlaybackControlsExt on AudioPlayerService {
  /// 打开网络地址。[headers] 会原样带给底层（Referer/UA 防盗链）。
  ///
  /// [meta] 非空时同步更新通知栏的 MediaItem 信息。
  /// [start] / [end] 用于 CUE 分轨：把播放区间交给 mpv 的 `start` / `end`
  /// 属性（换曲卸载时 media_kit 会自行重置为 `none`，不会串到下一首）。
  Future<void> _openMedia(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) async {
    if (meta != null) {
      _applyOpenMediaMeta(meta);
    }
    try {
      _userPaused = false;
      _interrupted = false;
      // 换曲：复位进度闸门与「提前结束」判定所依赖的快照。
      _progressGate.beginTrack();
      _lastProgressPosition = Duration.zero;
      _engineReportedCompleted = false;
      // 新曲尚未证明能播：要等位置真的推进才算「放出来了」。
      _hasAdvanced = false;
      // 播放前申请音频焦点（同时把 AudioAttributes 落成 music）。
      await _requestFocus();
      await _player.open(
        Media(url, httpHeaders: headers, start: start, end: end),
        play: true,
      );
      // 打开成功后才标记「已加载」，避免失败时被误判为可直接续播。
      _loadedId = meta?.id;
      // 引擎里已有真实媒体：恢复进度不再需要兜底。
      _clearResumeState();
      // 时长事件可能早于 _loadedId 就位（被上面那道闸挡掉了），这里补一次：
      // 系统媒体控制的时间轴端点依赖 MediaItem.duration，缺了进度条就拖不动。
      _syncMediaItemDuration();
    } catch (e) {
      _loadedId = null;
      AppLogger.instance.error(
        LogModule.playback,
        '引擎打开媒体失败',
        fields: {'kind': describeError(e), 'url': elide(url, max: 100)},
        exception: e,
      );
      rethrow;
    }
  }

  Future<void> _play() async {
    _userPaused = false;
    _interrupted = false;
    onBeforePlay?.call();
    await _requestFocus();
    await _player.play();
  }

  Future<void> _pause() async {
    _userPaused = true;
    _interrupted = false;
    await _player.pause();
    await _abandonFocus();
  }

  /// stop 的引擎侧动作；`super.stop()` 与最终状态广播留在主类覆写里。
  Future<void> _stopEngine() async {
    await _player.stop();
    // 停止后引擎里不再有可用媒体，清掉标记，下次播放会重新解析。
    _loadedId = null;
    _userPaused = false;
    _interrupted = false;
    await _abandonFocus();
    mediaItem.add(null);
  }

  Future<void> _seek(Duration position) async {
    // seek 目标较大时（刷新链接后续播、用户拖到中后段），装载/定位期间
    // 位置可能短暂回落到目标之前。开启抑制，避免 UI 闪回。
    _progressGate.expectSeekTo(position);
    // seek 后位置可能前跳，兜底判定不能沿用旧的位置缓存。
    if (position > _lastProgressPosition) _lastProgressPosition = position;
    await _player.seek(position);
  }

  Future<void> _skipToNext() async {
    _onSkip?.call(true);
  }

  Future<void> _skipToPrevious() async {
    _onSkip?.call(false);
  }

  Future<void> _setVolume(double volume) {
    // 用户主动调音量：作废 duck 记录，避免打断结束时把用户的新音量顶回去。
    _duck.onUserVolumeChange();
    return _player.setVolume(volume);
  }

  /// 静音/取消静音（记住上一次的可听音量）。
  Future<void> _toggleMute() async {
    // 用户主动静音：作废 duck 记录，避免打断结束把静音顶回有声。
    _duck.onUserVolumeChange();
    final current = _player.state.volume;
    if (current > 0) {
      _lastAudibleVolume = current;
      await _player.setVolume(0);
    } else {
      await _player.setVolume(
        _lastAudibleVolume > 0 ? _lastAudibleVolume : 100,
      );
    }
  }

  /// 播放速度（1.0 为原速）；同步到通知栏的 playbackState。
  Future<void> _setSpeed(double speed) async {
    final clamped = speed.clamp(
      AudioPlayerService.minSpeed,
      AudioPlayerService.maxSpeed,
    );
    await _player.setRate(clamped);
    _speedCtrl.add(clamped);
    playbackState.add(playbackState.value.copyWith(speed: clamped));
  }

  Future<void> _disposePlayer() async {
    await _completedSub?.cancel();
    await _interruptSub?.cancel();
    await _noisySub?.cancel();
    await _abandonFocus();
    for (final s in _subs) {
      await s.cancel();
    }
    await _positionCtrl.close();
    await _durationCtrl.close();
    await _speedCtrl.close();
    await _completedCtrl.close();
    await _advancedCtrl.close();
    await _player.dispose();
  }
}
