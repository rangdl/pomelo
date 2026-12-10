import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/playback_progress_gate.dart';

void main() {
  group('位置兜底完成', () {
    test('播放中且到达曲尾时触发一次', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: const Duration(minutes: 3),
          duration: const Duration(minutes: 3),
        ),
        isTrue,
      );
    });

    test('同一曲只触发一次', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      bool fire() => gate.shouldFireCompletion(
        playing: true,
        position: const Duration(minutes: 3),
        duration: const Duration(minutes: 3),
      );
      expect(fire(), isTrue);
      expect(fire(), isFalse);
    });

    test('换曲后复位，可以再次触发', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      gate.shouldFireCompletion(
        playing: true,
        position: const Duration(minutes: 3),
        duration: const Duration(minutes: 3),
      );
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: const Duration(minutes: 3),
          duration: const Duration(minutes: 3),
        ),
        isTrue,
      );
    });

    test('暂停在曲尾不触发（用户手动停在结尾不该自动切歌）', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: false,
          position: const Duration(minutes: 3),
          duration: const Duration(minutes: 3),
        ),
        isFalse,
      );
    });

    test('引擎已报 completed 时兜底不重复触发', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: const Duration(minutes: 3),
          duration: const Duration(minutes: 3),
          engineReportedCompleted: true,
        ),
        isFalse,
      );
    });

    test('时长未知时不触发（无法判断是否到结尾）', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: const Duration(minutes: 3),
          duration: Duration.zero,
        ),
        isFalse,
      );
    });

    test('未到曲尾（超出容差）不触发', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: const Duration(minutes: 2, seconds: 58),
          duration: const Duration(minutes: 3),
        ),
        isFalse,
      );
    });

    test('曲尾前 500ms 内视为到达（mpv 最后一次采样常差几毫秒）', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position:
              const Duration(minutes: 3) - const Duration(milliseconds: 300),
          duration: const Duration(minutes: 3),
        ),
        isTrue,
      );
    });

    test('位置为 0 不触发（避免刚 open 就被判完成）', () {
      final gate = PlaybackProgressGate();
      gate.beginTrack();
      expect(
        gate.shouldFireCompletion(
          playing: true,
          position: Duration.zero,
          duration: const Duration(seconds: 1),
        ),
        isFalse,
      );
    });
  });

  group('回退抑制', () {
    test('未开启时不抑制任何采样', () {
      final gate = PlaybackProgressGate();
      expect(gate.shouldSuppressRewind(Duration.zero), isFalse);
      expect(gate.shouldSuppressRewind(const Duration(minutes: 1)), isFalse);
    });

    test('目标为零不开启（确实要从头播）', () {
      final gate = PlaybackProgressGate();
      gate.expectSeekTo(Duration.zero);
      expect(gate.isSuppressingRewind, isFalse);
      expect(gate.shouldSuppressRewind(Duration.zero), isFalse);
    });

    test('开启后丢弃小于目标的采样', () {
      final gate = PlaybackProgressGate();
      final now = DateTime(2026, 12, 10, 12);
      gate.expectSeekTo(const Duration(seconds: 60), now: now);
      expect(gate.shouldSuppressRewind(Duration.zero, now: now), isTrue);
      expect(
        gate.shouldSuppressRewind(const Duration(seconds: 5), now: now),
        isTrue,
      );
      expect(
        gate.shouldSuppressRewind(
          const Duration(milliseconds: 59999),
          now: now,
        ),
        isTrue,
      );
    });

    test('位置追上目标后放行并解除抑制', () {
      final gate = PlaybackProgressGate();
      final now = DateTime(2026, 12, 10, 12);
      gate.expectSeekTo(const Duration(seconds: 60), now: now);
      expect(
        gate.shouldSuppressRewind(const Duration(seconds: 60), now: now),
        isFalse,
      );
      // 解除后，再小的位置也不拦。
      expect(gate.shouldSuppressRewind(Duration.zero, now: now), isFalse);
      expect(gate.isSuppressingRewind, isFalse);
    });

    test('超过超时后放行（seek 失败不能让位置永久冻结）', () {
      final gate = PlaybackProgressGate(
        rewindTimeout: const Duration(seconds: 12),
      );
      final start = DateTime(2026, 12, 10, 12);
      gate.expectSeekTo(const Duration(seconds: 60), now: start);
      final later = start.add(const Duration(seconds: 13));
      expect(gate.shouldSuppressRewind(Duration.zero, now: later), isFalse);
      expect(gate.isSuppressingRewind, isFalse);
    });

    test('超时边界前仍然抑制', () {
      final gate = PlaybackProgressGate(
        rewindTimeout: const Duration(seconds: 12),
      );
      final start = DateTime(2026, 12, 10, 12);
      gate.expectSeekTo(const Duration(seconds: 60), now: start);
      final justBefore = start.add(const Duration(seconds: 11));
      expect(gate.shouldSuppressRewind(Duration.zero, now: justBefore), isTrue);
    });

    test('clearRewindSuppression 立即解除', () {
      final gate = PlaybackProgressGate();
      gate.expectSeekTo(const Duration(seconds: 60));
      gate.clearRewindSuppression();
      expect(gate.shouldSuppressRewind(Duration.zero), isFalse);
    });

    test('beginTrack 会清掉上一曲留下的抑制状态', () {
      final gate = PlaybackProgressGate();
      gate.expectSeekTo(const Duration(seconds: 60));
      gate.beginTrack();
      expect(gate.shouldSuppressRewind(Duration.zero), isFalse);
    });
  });
}
