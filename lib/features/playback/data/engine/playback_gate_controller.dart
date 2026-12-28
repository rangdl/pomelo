part of '../audio_player_service.dart';

/// 进度闸门与完成判定：订阅引擎流、位置兜底完成、回退抑制、等待就绪。
extension PlaybackGateControllerExt on AudioPlayerService {
  void _wireStreams() {
    // mpv 的位置/时长流是单订阅的，整个应用只能 listen 一次：
    // 这里统一订阅，既广播给系统状态栏，也转发给 UI 用的广播流。
    _subs.add(_player.stream.position.listen(_onEnginePosition));
    _subs.add(
      _player.stream.duration.listen((v) {
        _durationCtrl.add(v);
        _syncMediaItemDuration();
        _broadcastState();
      }),
    );
    _subs.add(_player.stream.buffer.listen((_) => _broadcastPositionOnly()));
    _subs.add(_player.stream.buffering.listen((_) => _broadcastState()));
    _subs.add(_player.stream.playing.listen((_) => _broadcastState()));

    _completedSub = _player.stream.completed.listen((done) {
      if (!done) return;
      _engineReportedCompleted = true;
      _broadcastState();
      _emitCompleted(position: _lastProgressPosition, viaFallback: false);
    });
    // 不订阅 stream.error：mpv 的 error 日志混着大量可恢复的瞬时错误，
    // 据此停引擎会误伤正常播放。确定的失败由 open() 抛异常处理。
  }

  void _onEnginePosition(Duration v) {
    // 装载期的假回退（open 后位置从 0 重新计数、刷新链接后尚未 seek 到位）
    // 不往外发：否则进度条闪回 0:00、歌词滚回开头。
    if (_progressGate.shouldSuppressRewind(v)) return;
    if (_player.state.playing && v > _lastProgressPosition) {
      _lastProgressPosition = v;
    }
    // 位置真的在推进 = 引擎确实从链路里读到了数据并解码出来。
    //
    // 这是**唯一**可靠的「放出来了」信号：`open()` 返回只说明命令发出去
    // 了，`playing == true` 也只是「已下发播放指令」，两者都能在 mpv 根本
    // 没去拉流时成立。只有位置推进说明音频数据真的被读到并播了出来。
    // 用于给代理的连续失败计数归零，以及标记本曲已进入可播状态。
    if (v > Duration.zero && !_hasAdvanced) {
      _hasAdvanced = true;
      onPlaybackAdvanced?.call();
      if (!_advancedCtrl.isClosed) _advancedCtrl.add(null);
    }
    _positionCtrl.add(v);
    _broadcastPositionOnly();
    // 位置兜底：completed 事件偶发丢失时，靠位置到达曲尾补一次完成。
    if (_progressGate.shouldFireCompletion(
      playing: _player.state.playing,
      position: v,
      duration: effectiveDuration,
      engineReportedCompleted: _engineReportedCompleted,
    )) {
      AppLogger.instance.warn(
        LogModule.playback,
        '位置已到曲尾但未收到 completed，按完成处理',
        fields: {
          'position': v.toString(),
          'duration': effectiveDuration.toString(),
        },
      );
      _emitCompleted(position: v, viaFallback: true);
    }
  }

  /// 向上层发出一次「播放完成」。
  ///
  /// [position] 是本次完成时的有效播放位置：事件路径用缓存值（mpv 的实时
  /// 位置在 completed 时可能已被清零），兜底路径用触发它的那次采样。
  void _emitCompleted({required Duration position, required bool viaFallback}) {
    final total = effectiveDuration;
    final event = PlaybackCompleted(
      position: position,
      duration: total,
      viaFallback: viaFallback,
    );
    if (!_completedCtrl.isClosed) _completedCtrl.add(event);
    onPlaybackCompleted?.call(event);
  }

  /// 记录「上层即将 seek 到 [target]」，在真正 seek 之前就抑制假回退。
  ///
  /// 刷新链接的场景是：先 open（位置归零）→ 再 seek 回原位置。中间那段
  /// 零位置采样会外发，必须提前拦。上层在 `open` 之后、`seek` 之前调用。
  void _expectSeekTo(Duration target) => _progressGate.expectSeekTo(target);

  /// 解除回退抑制（上层决定不再续播时调用）。
  void _clearSeekExpectation() => _progressGate.clearRewindSuppression();

  /// 等到「链路确实已经流出数据」再返回。
  ///
  /// 冷启动续播要先 seek 回上次的位置，而 seek 会向本地代理发**带 Range 的
  /// 请求**；代理那一段必须等上游响应头才知道真实总长度、才能回 206，冷启动
  /// 时上游还要做 TLS 握手，这一等就是一两秒。此时 mpv 刚 open 完、连接还没
  /// 走顺，等不到这条 Range 响应就报 `Failed to open`——表现为「只有冷启动
  /// 接着上次那首歌播才会失败，正常从头播没事」（从头播是 `bytes=0-`，
  /// 代理不转发 Range，可以边转边存）。
  ///
  /// 判据用 [buffered] > 0 而不是 `buffering == false`：后者受 `cache-secs`
  /// 影响，要等缓存攒够 30 秒才翻转，太晚。
  Future<bool> _waitUntilReady({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (buffered > Duration.zero || position > Duration.zero) return true;
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      // 用户中途暂停/切歌时不必再等：上层会用代次守卫丢掉结果。
      if (buffered > Duration.zero || position > Duration.zero) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }
}
