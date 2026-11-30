import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/duck_volume_controller.dart';

void main() {
  test('duck 开始时音量降到 30%，结束时还原', () {
    final c = DuckVolumeController();
    expect(c.onDuckStart(80), closeTo(24, 0.001));
    expect(c.isDucked, isTrue);
    expect(c.onDuckEnd(24), 80);
    expect(c.isDucked, isFalse);
  });

  test('连续 duck 不重复叠乘（始终以第一次音量 × 30%）', () {
    final c = DuckVolumeController();
    c.onDuckStart(80); // 记录 80
    final second = c.onDuckStart(24); // 再次 duck，仍以 80 为基准
    expect(second, closeTo(24, 0.001));
    expect(c.onDuckEnd(24), 80);
  });

  test('用户 duck 期间主动调音量后不还原（不顶回用户的新音量）', () {
    final c = DuckVolumeController();
    c.onDuckStart(80);
    // 用户在 duck 期间把音量调到 50（走用户调音量入口，作废 duck 记录）。
    c.onUserVolumeChange();
    expect(c.onDuckEnd(50), isNull);
  });

  test('用户主动调音量会作废 duck 记录', () {
    final c = DuckVolumeController();
    c.onDuckStart(80);
    c.onUserVolumeChange();
    expect(c.isDucked, isFalse);
    // 之后即使音量变低也不还原（记录已作废）。
    expect(c.onDuckEnd(10), isNull);
  });

  test('未 duck 时结束不还原', () {
    final c = DuckVolumeController();
    expect(c.onDuckEnd(80), isNull);
  });
}
