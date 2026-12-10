import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/playback_recovery.dart';

/// 播放失败的分类与自愈预算。
///
/// 要防的回归：
/// 1. 断网时跳歌 —— 跳十首全失败，还会触发代理的连续失败熔断把播放停掉；
/// 2. 鉴权失败自动重试 —— 换一百次也不会替用户登录；
/// 3. 自愈无限重试 —— 退避必须有上限，用尽后回到「跳下一首」。
void main() {
  group('失败分类', () {
    test('断网时一律归为 networkUnavailable，压过其它特征', () {
      expect(
        classifyPlaybackFailure(error: 'AUTH_REQUIRED', hasNetwork: false),
        PlaybackFailureKind.networkUnavailable,
      );
    });

    test('插件错误码：鉴权 / 付费 / 不支持', () {
      expect(
        classifyPlaybackFailure(
          error: const _FakeError('AUTH_EXPIRED'),
          hasNetwork: true,
        ),
        PlaybackFailureKind.authRequired,
      );
      expect(
        classifyPlaybackFailure(
          error: const _FakeError('VIP_REQUIRED'),
          hasNetwork: true,
        ),
        PlaybackFailureKind.paidContent,
      );
      expect(
        classifyPlaybackFailure(
          error: const _FakeError('UNSUPPORTED'),
          hasNetwork: true,
        ),
        PlaybackFailureKind.unsupported,
      );
    });

    test('网络类异常文本 → 瞬时失败', () {
      for (final text in [
        'SocketException: Failed host lookup',
        'Connection reset by peer',
        'TimeoutException after 0:00:45',
      ]) {
        expect(
          classifyPlaybackFailure(error: text, hasNetwork: true),
          PlaybackFailureKind.transientResolution,
          reason: text,
        );
      }
    });

    test('认不出来的错误按瞬时失败（宁可多试一次）', () {
      expect(
        classifyPlaybackFailure(error: '???', hasNetwork: true),
        PlaybackFailureKind.transientResolution,
      );
      expect(
        classifyPlaybackFailure(error: null, hasNetwork: true),
        PlaybackFailureKind.transientResolution,
      );
    });

    test('用户取消单独归类，不触发任何动作', () {
      final kind = classifyPlaybackFailure(
        error: const _FakeError('USER_CANCELED'),
        hasNetwork: true,
      );
      expect(kind, PlaybackFailureKind.userCanceled);
      expect(kind.autoRecoverable, isFalse);
      expect(kind.needsPersistentNotice, isFalse);
    });
  });

  group('分类的语义', () {
    test('断网与瞬时失败可自愈', () {
      expect(PlaybackFailureKind.networkUnavailable.autoRecoverable, isTrue);
      expect(PlaybackFailureKind.transientResolution.autoRecoverable, isTrue);
      expect(PlaybackFailureKind.unknown.autoRecoverable, isTrue);
    });

    test('鉴权 / 付费 / 不支持需要常驻提示', () {
      for (final kind in [
        PlaybackFailureKind.authRequired,
        PlaybackFailureKind.paidContent,
        PlaybackFailureKind.unsupported,
      ]) {
        expect(kind.needsPersistentNotice, isTrue, reason: kind.name);
      }
    });

    test('断网不消耗重试预算（等再久都不该把次数用光）', () {
      expect(PlaybackFailureKind.networkUnavailable.consumesBudget, isFalse);
      expect(PlaybackFailureKind.transientResolution.consumesBudget, isTrue);
    });
  });

  group('退避预算', () {
    test('前台按 1/2/4/8s 递增', () {
      final budget = PlaybackRecoveryBudget();
      final delays = <Duration>[];
      while (true) {
        final d = budget.nextDelay(foreground: true);
        if (d == null) break;
        delays.add(d);
        budget.consume();
      }
      expect(delays, const [
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 4),
        Duration(seconds: 8),
      ]);
    });

    test('用尽后返回 null（调用方据此跳下一首）', () {
      final budget = PlaybackRecoveryBudget();
      for (var i = 0; i < 4; i++) {
        budget.consume();
      }
      expect(budget.exhausted, isTrue);
      expect(budget.nextDelay(foreground: true), isNull);
    });

    test('后台按 30/60/120s，超出取最后一档', () {
      final budget = PlaybackRecoveryBudget();
      expect(budget.nextDelay(foreground: false), const Duration(seconds: 30));
      budget.consume();
      expect(budget.nextDelay(foreground: false), const Duration(seconds: 60));
      budget.consume();
      expect(budget.nextDelay(foreground: false), const Duration(seconds: 120));
      budget.consume();
      // 第 4 次后台重试仍是 120s（不额外放大，避免睡到天荒地老）。
      expect(budget.nextDelay(foreground: false), const Duration(seconds: 120));
    });

    test('复位后从头开始', () {
      final budget = PlaybackRecoveryBudget();
      budget.consume();
      budget.consume();
      budget.reset();
      expect(budget.attempts, 0);
      expect(budget.nextDelay(foreground: true), const Duration(seconds: 1));
    });

    test('前后台切换不跳级（按次数推进，不按时间）', () {
      final budget = PlaybackRecoveryBudget();
      budget.consume();
      // 第 1 次之后切后台：仍是后台表第 1 项。
      expect(budget.nextDelay(foreground: false), const Duration(seconds: 60));
      // 再切回前台：前台表第 1 项。
      expect(budget.nextDelay(foreground: true), const Duration(seconds: 2));
    });
  });
}

/// 模拟带 `code` 字段的插件异常（真实类型在 runtime 层，domain 不依赖它）。
class _FakeError {
  const _FakeError(this.code);
  final String code;
}
