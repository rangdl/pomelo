part of '../audio_player_service.dart';

/// 打断结束时是否应自动续播。
///
/// 只有「暂停由系统打断造成」且「用户没在暂停期间动过手」两个条件同时
/// 成立才续播：
///
/// | 场景 | interrupted | userPaused | 结果 |
/// |---|---|---|---|
/// | 来电打断 → 挂断 | true  | false | 续播 |
/// | 用户暂停 → 来电 → 挂断 | false | true  | 保持暂停 |
/// | 导航播报打断 → 结束 | true  | false | 续播 |
/// | 拔耳机 | （置 userPaused） | true | 保持暂停 |
///
/// 单独用 `!userPaused` 判断是错的：打断/拔耳机是直接调引擎 pause 的，
/// 不会置 `userPaused`，用户此前的暂停会被打断结束覆盖成「继续播放」。
bool shouldResumeAfterInterruption({
  required bool interrupted,
  required bool userPaused,
  required AudioInterruptionType type,
  required bool playing,
}) =>
    interrupted &&
    !userPaused &&
    type == AudioInterruptionType.pause &&
    !playing;

extension AudioFocusControllerExt on AudioPlayerService {
  /// 若当前处于 duck 降音态，还原到降音前的音量。
  void _restoreDuckedVolume() {
    final restore = _duck.onDuckEnd(_player.state.volume);
    if (restore != null) _player.setVolume(restore);
  }

  Future<void> _setupAudioSession() async {
    try {
      final session = await AudioSession.instance;
      // 声明为音乐播放：content type = music，usage = media。
      await session.configure(const AudioSessionConfiguration.music());
      _session = session;

      // 来电/其它 App 抢占焦点时暂停；短暂打断（如导航播报）结束后恢复。
      _interruptSub = session.interruptionEventStream.listen((event) {
        if (!event.begin) {
          // 打断结束：先把 duck 期间降下去的音量还原，再处理播放恢复。
          _restoreDuckedVolume();
          // 只在「这次暂停是系统打断造成的」且用户没动过手时恢复。
          if (shouldResumeAfterInterruption(
            interrupted: _interrupted,
            userPaused: _userPaused,
            type: event.type,
            playing: _player.state.playing,
          )) {
            _interrupted = false;
            onBeforePlay?.call();
            _player.play();
          }
          return;
        }
        if (event.type == AudioInterruptionType.duck) {
          _player.setVolume(_duck.onDuckStart(_player.state.volume));
        } else {
          // pause / unknown：直接暂停，避免和其它音频混播。
          // 记下「这次是系统打断」，打断结束后才有依据决定是否续播。
          if (_player.state.playing) {
            _interrupted = true;
            _player.pause();
          }
        }
      });

      // 拔耳机等 becoming noisy 事件：暂停。
      //
      // 同样置 `_interrupted`：拔耳机后打断结束会自动续播，声音直接外放，
      // 是用户最不希望发生的情况之一。置位后「用户没动过手才恢复」的
      // 判据仍然成立，但拔耳机属于「用户主动停止外放」，不应自动恢复，
      // 因此这里额外把 `_userPaused` 也置上。
      _noisySub = session.becomingNoisyEventStream.listen((_) {
        if (_player.state.playing) {
          _userPaused = true;
          _player.pause();
        }
      });
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '音频会话初始化失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 申请音频焦点（播放前调用）。
  Future<void> _requestFocus() async {
    try {
      await _session?.setActive(true);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '申请音频焦点失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 释放音频焦点（暂停/停止后调用）。
  Future<void> _abandonFocus() async {
    try {
      await _session?.setActive(false);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '释放音频焦点失败',
        fields: {'kind': describeError(e)},
      );
    }
  }
}
