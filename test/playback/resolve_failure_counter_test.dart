import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/resolve_failure_counter.dart';

/// 连续「取链失败」计数的去重与清零语义。
void main() {
  test('同一首重复失败只计一次', () {
    final counter = ResolveFailureCounter();
    // 播放前预解析、播放器请求、链接过期重取都会上报同一首。
    expect(counter.failure('a'), 1);
    expect(counter.failure('a'), 1);
    expect(counter.failure('a'), 1);
    expect(counter.failures, 1);
  });

  test('不同曲目各计一次，连续累加', () {
    final counter = ResolveFailureCounter();
    expect(counter.failure('a'), 1);
    expect(counter.failure('b'), 2);
    expect(counter.failure('c'), 3);
  });

  test('成功一次即清零，失败过的曲目可以重新计数', () {
    final counter = ResolveFailureCounter();
    counter.failure('a');
    counter.failure('b');
    expect(counter.failures, 2);

    counter.success();
    expect(counter.failures, 0);
    // 清零后同一首再次失败要重新计，不能被旧记录挡住。
    expect(counter.failure('a'), 1);
  });

  test('reset 清空，与 success 行为一致', () {
    final counter = ResolveFailureCounter();
    counter.failure('a');
    counter.reset();
    expect(counter.failures, 0);
    expect(counter.failure('a'), 1);
  });

  test('未失败过时 success 不产生额外状态', () {
    final counter = ResolveFailureCounter();
    counter.success();
    expect(counter.failures, 0);
    expect(counter.failure('a'), 1);
  });
}
