import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/resolve_budget.dart';

/// 取链总预算（A5 B 方案）：每轮迭代前问一句「还有时间吗」。
///
/// 不做单次调用超时——超时不会真正取消 isolate 里的调用，
/// 只会在宿主侧留一个僵尸 Future。这里只保证**不会无限串行等下去**。
void main() {
  group('ResolveBudget', () {
    late DateTime now;
    ResolveBudget budget({int seconds = 60}) => ResolveBudget(
      total: Duration(seconds: seconds),
      clock: () => now,
    );

    setUp(() => now = DateTime(2026, 12, 10, 12));

    test('未开始时剩余时间等于总额', () {
      final b = budget();
      expect(b.started, isFalse);
      expect(b.remaining, const Duration(seconds: 60));
      expect(b.canContinue, isTrue);
    });

    test('开始计时后按真实流逝扣减', () {
      final b = budget()..start();
      now = now.add(const Duration(seconds: 20));
      expect(b.remaining, const Duration(seconds: 40));
      expect(b.elapsed, const Duration(seconds: 20));
      expect(b.canContinue, isTrue);
    });

    test('超时后耗尽且剩余不为负', () {
      final b = budget()..start();
      now = now.add(const Duration(seconds: 75));
      expect(b.remaining, Duration.zero);
      expect(b.exhausted, isTrue);
      expect(b.canContinue, isFalse);
    });

    test('刚好到点算耗尽（边界）', () {
      final b = budget()..start();
      now = now.add(const Duration(seconds: 60));
      expect(b.exhausted, isTrue);
    });

    test('重复 start 不会续命（否则预算形同虚设）', () {
      final b = budget()..start();
      now = now.add(const Duration(seconds: 30));
      b.start(); // 再调一次
      now = now.add(const Duration(seconds: 31));
      expect(b.exhausted, isTrue, reason: '每轮迭代都 start 一次就永远用不完，预算失去意义');
    });

    test('耗尽异常带上总额与尝试次数，便于日志', () {
      const e = ResolveBudgetExhausted(Duration(seconds: 60), attempts: 3);
      expect(e.total, const Duration(seconds: 60));
      expect(e.attempts, 3);
      expect(e.toString(), contains('60'));
      expect(e.toString(), contains('3'));
    });
  });
}
