import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/domain/lyric_request.dart';
import 'package:pomelo/shared/models/lyric_doc.dart';

/// 歌词请求的三层保护：去重、负缓存、重试。
void main() {
  group('并发去重', () {
    test('相同 key 的并发请求只执行一次', () async {
      final dedup = LyricRequestDeduplicator();
      var calls = 0;
      Future<LyricDoc?> load() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return const LyricDoc(content: '[00:00.00]词');
      }

      final results = await Future.wait([
        dedup.run('k', load),
        dedup.run('k', load),
        dedup.run('k', load),
      ]);
      expect(calls, 1, reason: '三次并发请求应共享同一次执行');
      expect(results.every((r) => r?.content == '[00:00.00]词'), isTrue);
    });

    test('不同 key 各执行一次', () async {
      final dedup = LyricRequestDeduplicator();
      var calls = 0;
      Future<LyricDoc?> load() async {
        calls++;
        return null;
      }

      await Future.wait([dedup.run('a', load), dedup.run('b', load)]);
      expect(calls, 2);
    });

    test('请求结束后清理，下次重新执行', () async {
      final dedup = LyricRequestDeduplicator();
      var calls = 0;
      Future<LyricDoc?> load() async {
        calls++;
        return null;
      }

      await dedup.run('k', load);
      expect(dedup.inFlightCount, 0);
      await dedup.run('k', load);
      expect(calls, 2, reason: '去重只针对并发，不承担缓存职责');
    });

    test('失败不缓存：异常传给所有等待者，下次仍会重试', () async {
      final dedup = LyricRequestDeduplicator();
      var calls = 0;
      Future<LyricDoc?> failing() async {
        calls++;
        throw StateError('boom');
      }

      await expectLater(dedup.run('k', failing), throwsStateError);
      expect(dedup.inFlightCount, 0);
      await expectLater(dedup.run('k', failing), throwsStateError);
      expect(calls, 2);
    });
  });

  group('负缓存', () {
    late DateTime now;
    LyricNotFoundCache cache() => LyricNotFoundCache(
      ttl: const Duration(minutes: 5),
      capacity: 3,
      clock: () => now,
    );

    setUp(() => now = DateTime(2026, 12, 10, 12));

    test('未记录时不算缺失', () {
      expect(cache().isMissing('k'), isFalse);
    });

    test('记录后命中', () {
      final c = cache()..markMissing('k');
      expect(c.isMissing('k'), isTrue);
    });

    test('TTL 到期后失效（用户可能刚补了歌词）', () {
      final c = cache()..markMissing('k');
      now = now.add(const Duration(minutes: 4));
      expect(c.isMissing('k'), isTrue);
      now = now.add(const Duration(minutes: 2));
      expect(c.isMissing('k'), isFalse);
    });

    test('找到歌词后清掉负缓存', () {
      final c = cache()..markMissing('k');
      c.markFound('k');
      expect(c.isMissing('k'), isFalse);
    });

    test('超过容量时淘汰最旧的', () {
      final c = cache();
      c
        ..markMissing('a')
        ..markMissing('b')
        ..markMissing('c')
        ..markMissing('d');
      expect(c.length, 3);
      expect(c.isMissing('a'), isFalse, reason: '最旧的应被淘汰');
      expect(c.isMissing('d'), isTrue);
    });

    test('重复记录同一 key 不会重复占位', () {
      final c = cache()
        ..markMissing('a')
        ..markMissing('a');
      expect(c.length, 1);
    });
  });

  group('正向缓存', () {
    const doc1 = LyricDoc(content: '[00:00.00]一');
    const doc2 = LyricDoc(content: '[00:00.00]二');

    test('命中时返回缓存并刷新最近使用顺序', () {
      final c = LyricDocCache(capacity: 2)
        ..put('a', doc1)
        ..put('b', doc2);
      expect(c.get('a'), doc1);
      c.put('c', const LyricDoc(content: '[00:00.00]三'));
      expect(c.length, 2);
      expect(c.get('b'), isNull, reason: '最久未使用的 b 应被淘汰');
      expect(c.get('a'), doc1);
    });

    test('同一 key 重复写入不重复占位', () {
      final c = LyricDocCache(capacity: 2)
        ..put('a', doc1)
        ..put('a', doc2);
      expect(c.length, 1);
      expect(c.get('a'), doc2);
    });

    test('超过容量时淘汰最旧条目', () {
      final c = LyricDocCache(capacity: 2)
        ..put('a', doc1)
        ..put('b', doc2)
        ..put('c', doc1);
      expect(c.length, 2);
      expect(c.get('a'), isNull);
      expect(c.get('b'), doc2);
      expect(c.get('c'), doc1);
    });
  });

  group('重试策略', () {
    const policy = LyricRetryPolicy(
      maxAttempts: 3,
      baseDelay: Duration(milliseconds: 400),
    );

    test('按指数退避：400ms → 800ms，用完返回 null', () {
      expect(policy.delayAfter(0), const Duration(milliseconds: 400));
      expect(policy.delayAfter(1), const Duration(milliseconds: 800));
      expect(policy.delayAfter(2), isNull);
    });

    test('网络类错误可重试', () {
      for (final e in [
        'SocketException: Connection refused',
        'TimeoutException after 0:00:30',
        'Failed host lookup: api.example.com',
      ]) {
        expect(LyricRetryPolicy.isRetryable(e), isTrue, reason: e);
      }
    });

    test('鉴权 / 不支持 / 格式错误不重试', () {
      for (final e in [
        'AUTH_REQUIRED',
        '插件未登录',
        'UNSUPPORTED',
        'FormatException: bad json',
      ]) {
        expect(LyricRetryPolicy.isRetryable(e), isFalse, reason: e);
      }
    });

    test('null 不重试', () {
      expect(LyricRetryPolicy.isRetryable(null), isFalse);
    });
  });
}
