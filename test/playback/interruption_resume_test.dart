import 'package:audio_session/audio_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/audio_player_service.dart';

/// 打断结束后是否续播的判定。
///
/// 回归：原来只看 `!_userPaused`。中断/拔耳机是直接调引擎 pause 的，
/// 不会置 `_userPaused`，于是用户此前的暂停会被打断结束覆盖成
/// 「继续播放」——挂个电话，音乐自己响起来。
void main() {
  bool resume({
    required bool interrupted,
    required bool userPaused,
    AudioInterruptionType type = AudioInterruptionType.pause,
    bool playing = false,
  }) => shouldResumeAfterInterruption(
    interrupted: interrupted,
    userPaused: userPaused,
    type: type,
    playing: playing,
  );

  test('系统打断导致暂停，打断结束后续播', () {
    expect(resume(interrupted: true, userPaused: false), isTrue);
  });

  test('用户先按下暂停，打断结束后保持暂停', () {
    // 这是原实现漏掉的情形：此时 interrupted 为假，不该被恢复。
    expect(resume(interrupted: false, userPaused: true), isFalse);
  });

  test('拔耳机：置了 userPaused，不自动外放', () {
    expect(resume(interrupted: true, userPaused: true), isFalse);
  });

  test('打断期间用户已经手动续播（playing 为真）时不重复 play', () {
    expect(
      resume(interrupted: true, userPaused: false, playing: true),
      isFalse,
    );
  });

  test('非 pause 类型的打断（导航播报 duck 等）不触发续播', () {
    for (final type in AudioInterruptionType.values) {
      if (type == AudioInterruptionType.pause) continue;
      expect(
        resume(interrupted: true, userPaused: false, type: type),
        isFalse,
        reason: '$type 不该触发续播',
      );
    }
  });

  test('什么都没发生过时不续播', () {
    expect(resume(interrupted: false, userPaused: false), isFalse);
  });
}
