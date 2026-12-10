import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/audio_player_service.dart';

void main() {
  group('PlaybackCompleted 已播比例', () {
    test('正常播完：比例接近 1', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 3),
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, 1.0);
      expect(e.looksTruncated, isFalse);
    });

    test('时长未知时比例与截断判定都返回「无法判断」', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 1),
        duration: Duration.zero,
      );
      expect(e.playedRatio, isNull);
      // 没有依据就不拦：误伤正常播放比漏判更贵。
      expect(e.looksTruncated, isFalse);
    });

    test('位置为 0（mpv 在 completed 时清零）会被判为截断', () {
      // 这正是要修的 bug：事件路径若直接读实时位置会拿到 0，
      // 从而把正常播完误判为截断。调用方必须传缓存的「最后推进位置」。
      const e = PlaybackCompleted(
        position: Duration.zero,
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, 0.0);
      expect(e.looksTruncated, isTrue);
    });

    test('播到一半就结束视为截断', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 1, seconds: 30),
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, 0.5);
      expect(e.looksTruncated, isTrue);
    });

    test('刚好 80% 不算截断（边界）', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 2, seconds: 24),
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, closeTo(0.8, 1e-9));
      expect(e.looksTruncated, isFalse);
    });

    test('略低于 80% 算截断', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 2, seconds: 23),
        duration: Duration(minutes: 3),
      );
      expect(e.looksTruncated, isTrue);
    });

    test('位置超过时长时比例夹到 1（seek 越界等边界情况）', () {
      const e = PlaybackCompleted(
        position: Duration(minutes: 4),
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, 1.0);
      expect(e.looksTruncated, isFalse);
    });

    test('位置为负时不崩溃', () {
      const e = PlaybackCompleted(
        position: Duration(seconds: -5),
        duration: Duration(minutes: 3),
      );
      expect(e.playedRatio, 0.0);
      expect(e.looksTruncated, isTrue);
    });

    test('viaFallback 只做标记，不参与判定', () {
      const viaEvent = PlaybackCompleted(
        position: Duration(minutes: 3),
        duration: Duration(minutes: 3),
      );
      const viaFallback = PlaybackCompleted(
        position: Duration(minutes: 3),
        duration: Duration(minutes: 3),
        viaFallback: true,
      );
      expect(viaEvent.looksTruncated, viaFallback.looksTruncated);
    });
  });
}
