import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/player_actions.dart';

/// 播放错误探测的判据。
///
/// 真实事故（iOS，v0.9.4）：单曲循环第二遍播 2 秒就停，日志里
/// `播放失败 ... position=2s`。原因是上一遍播到结尾时 mpv 发的
/// `Error decoding audio.` 在新一遍已经开始（代次已自增）之后才送达，
/// 而探测拿「错误到达那一刻的位置」当基准——那还是上一遍结尾的十几秒，
/// 新一遍从 0 开始，`nowPos > 基准` 永远不成立，正常播放被判成卡死。
///
/// 现在改为现采两个样本，只问「现在还在不在推进」。
void main() {
  group('isPlaybackStuck', () {
    test('位置在推进：不算卡死', () {
      expect(
        PlayerActions.isPlaybackStuck(
          first: const Duration(seconds: 1),
          second: const Duration(seconds: 2),
          completed: false,
          playing: true,
          buffered: const Duration(seconds: 30),
        ),
        isFalse,
      );
    });

    test('播到结尾停在末尾：不算卡死（keep-open 下这是正常状态）', () {
      expect(
        PlayerActions.isPlaybackStuck(
          first: const Duration(seconds: 60),
          second: const Duration(seconds: 60),
          completed: true,
          playing: false,
          buffered: const Duration(seconds: 60),
        ),
        isFalse,
      );
    });

    test('播放态且缓冲区在前方：只是在缓冲，不算卡死', () {
      expect(
        PlayerActions.isPlaybackStuck(
          first: const Duration(seconds: 3),
          second: const Duration(seconds: 3),
          completed: false,
          playing: true,
          buffered: const Duration(seconds: 20),
        ),
        isFalse,
      );
    });

    test('没推进、没播完、缓冲区也不在前方：判定卡死', () {
      expect(
        PlayerActions.isPlaybackStuck(
          first: const Duration(seconds: 2),
          second: const Duration(seconds: 2),
          completed: false,
          playing: false,
          buffered: const Duration(seconds: 2),
        ),
        isTrue,
      );
    });

    test('位置回退（重播/seek 回开头）不算推进，交给其它判据', () {
      // 回退本身不构成「在播」的证据；若已播完或仍在缓冲，仍应放行。
      expect(
        PlayerActions.isPlaybackStuck(
          first: const Duration(seconds: 60),
          second: Duration.zero,
          completed: false,
          playing: true,
          buffered: const Duration(seconds: 5),
        ),
        isFalse,
      );
    });
  });
}
