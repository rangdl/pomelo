import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/domain/lyric_request.dart';
import 'package:pomelo/shared/models/lyric_doc.dart';

/// 回归：歌词去重不能在清理时死锁。
///
/// 这曾是真实 bug：`whenComplete(() => _inFlight.remove(key))` 中
/// `Map.remove` 返回被移除的 Future 本身，`whenComplete` 把它当成
/// 「还要再等这个 Future」，于是这个 Future 等自己，永远不会完成——
/// 表现为歌词请求永久挂起。
///
/// 现在清理改走 `then(_, onError:)`。这里用短超时盯住它别再退化。
void main() {
  test('去重后的 Future 会正常完成（不死锁）', () async {
    final dedup = LyricRequestDeduplicator();
    final result = await dedup
        .run('k', () async => const LyricDoc(content: '[00:00.00]词'))
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => throw StateError('去重 Future 未完成，疑似又死锁了'),
        );
    expect(result?.content, '[00:00.00]词');
  });

  test('失败路径也不会留下挂起的 Future', () async {
    final dedup = LyricRequestDeduplicator();
    await expectLater(
      dedup
          .run('k', () async => throw StateError('boom'))
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () => throw StateError('失败路径未能及时结束'),
          ),
      throwsStateError,
    );
    // 清理后同一个 key 可以重新执行。
    final retried = await dedup.run(
      'k',
      () async => const LyricDoc(content: 'retry'),
    );
    expect(retried?.content, 'retry');
  });
}
