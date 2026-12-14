import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/playback_position_sampler.dart';

/// 游标位置采样。
///
/// 回归：切歌时只把 `lastPosition` 置空，没有挡住「切歌瞬间在途的旧曲
/// 位置」。它到达后被记成新曲的进度，连同新曲索引一起写进游标，重启后
/// 新曲直接从旧曲的进度开始播。
void main() {
  test('同一首歌内连续位置都被采纳，重复值被跳过', () {
    final sampler = PlaybackPositionSampler();
    expect(sampler.accept(const Duration(seconds: 1)), isTrue);
    expect(sampler.accept(const Duration(seconds: 2)), isTrue);
    expect(
      sampler.accept(const Duration(seconds: 2)),
      isFalse,
      reason: '重复值不该触发写盘',
    );
    expect(sampler.last, const Duration(seconds: 2));
  });

  test('负值不采纳', () {
    final sampler = PlaybackPositionSampler();
    expect(sampler.accept(const Duration(seconds: -1)), isFalse);
    expect(sampler.last, isNull);
  });

  test('切歌后第一条位置事件丢弃，第二条起才采纳', () {
    final sampler = PlaybackPositionSampler();
    sampler.accept(const Duration(minutes: 3));

    sampler.onTrackChanged();
    expect(sampler.last, isNull, reason: '切歌要清掉旧位置');

    // 这条可能是旧曲的尾巴（切歌瞬间在途），必须丢弃。
    expect(
      sampler.accept(const Duration(minutes: 3, seconds: 1)),
      isFalse,
      reason: '切歌后的第一条位置不可信',
    );
    // 下一条才是新曲的真实进度。
    expect(sampler.accept(const Duration(seconds: 2)), isTrue);
    expect(sampler.last, const Duration(seconds: 2));
  });

  test('切歌后恰好没有在途事件时，只是多丢一条', () {
    final sampler = PlaybackPositionSampler();
    sampler.onTrackChanged();
    // 新曲的第一条被当成「可能是在途的旧曲」丢掉。
    expect(sampler.accept(const Duration(seconds: 1)), isFalse);
    // 但 writeCursor 有 player.displayPosition 兜底，位置不会丢；
    // 这里验证的是「从第二条起就恢复正常」。
    expect(sampler.accept(const Duration(seconds: 2)), isTrue);
  });

  test('连续切歌时每条都会重新进入等待', () {
    final sampler = PlaybackPositionSampler();
    sampler.onTrackChanged();
    sampler.accept(const Duration(seconds: 1)); // 丢弃
    sampler.accept(const Duration(seconds: 2)); // 采纳
    sampler.onTrackChanged();
    expect(sampler.accept(const Duration(seconds: 2)), isFalse, reason: '又切歌了');
    expect(sampler.accept(const Duration(seconds: 3)), isTrue);
  });
}
