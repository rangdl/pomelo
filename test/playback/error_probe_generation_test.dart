import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/application/playback_generation.dart';

/// 播放代次：延迟任务必须能判断「我属于哪一轮」。
///
/// 单曲循环重播的是同一首歌，`nowPlaying.id` 前后不变，所以「按 id 去重」
/// 挡不住跨轮次的延迟任务。播放失败探测就是栽在这里：上一遍末尾挂的
/// 3 秒探测在重播后照常触发，拿重播前的位置当基准，而重播后位置已回到
/// 开头，必然判成「卡住」，于是停掉引擎——表现为「单曲循环播到第二遍
/// 只播两秒就停」。
void main() {
  test('current 反映当前代次，且不会自己推进', () {
    final gen = PlaybackGeneration();
    expect(gen.current, 0);
    expect(gen.current, 0, reason: '读取不应改变代次');

    final first = gen.start();
    expect(gen.current, first);
  });

  test('重播同一首也会推进代次，旧探测因此失效', () {
    final gen = PlaybackGeneration();
    final firstPlay = gen.start();
    final probeGeneration = gen.current;
    expect(probeGeneration, firstPlay);

    // 单曲循环重播：同一首，但代次必须变。
    gen.start();
    expect(gen.current, isNot(probeGeneration), reason: '重播必须让上一轮的延迟任务失效');
  });

  test('isStale 与 current 一致：同代次不算过期', () {
    final gen = PlaybackGeneration();
    final token = gen.start();
    expect(gen.isStale(token), isFalse);
    expect(gen.current, token);

    gen.start();
    expect(gen.isStale(token), isTrue);
  });

  test('invalidate 也能让在途任务过期', () {
    final gen = PlaybackGeneration();
    final token = gen.start();
    gen.invalidate();
    expect(gen.isStale(token), isTrue);
  });
}
