import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/playback_generation.dart';

void main() {
  test('start 后未再次开始则不算过期', () {
    final g = PlaybackGeneration();
    final t = g.start();
    expect(g.isStale(t), isFalse);
  });

  test('发起新播放后，旧代次过期', () {
    final g = PlaybackGeneration();
    final first = g.start();
    final second = g.start();
    expect(g.isStale(first), isTrue);
    expect(g.isStale(second), isFalse);
  });

  test('invalidate 让在途请求全部过期（暂停未加载曲目）', () {
    final g = PlaybackGeneration();
    final t = g.start();
    g.invalidate();
    expect(g.isStale(t), isTrue);
  });

  test('模拟切歌竞态：慢取链返回时旧代次已过期', () async {
    final g = PlaybackGeneration();
    var openedOld = false;
    Future<void> slowResolve(int token) async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 取链返回后检查代次，过期则放弃 open。
      if (!g.isStale(token)) openedOld = true;
    }

    final oldToken = g.start();
    final slow = slowResolve(oldToken);
    // 用户在取链期间点了新歌。
    g.start();
    await slow;
    expect(openedOld, isFalse);
  });
}
