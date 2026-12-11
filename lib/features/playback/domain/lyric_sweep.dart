/// 逐字扫光（karaoke sweep）的纯算法。
///
/// 移植自 md3Music `lib/widgets/apple_lyrics/renderers/lyric_sweep_fill.dart`
/// （它自己又移植自 myune 的 `karaoke_sweep_path.dart` + `karaoke_ink.frag`）。
///
/// **为什么不是「到点变色」**：逐字跳变（`pos >= word.time ? 亮 : 暗`）在听感上
/// 是「一个字啪一下亮起来」，没有过渡。md3Music / myune / Apple Music 用的都是
/// 「扫光」：一条**带羽化的光带**从左往右连续扫过整行，前端两侧各有一条过渡带，
/// 字在光带经过时是渐变的。
///
/// 三个要素：
/// 1. **前端位置**按「已唱字的墨迹宽度累计 + 当前字内进度 × 当前字宽」推进。
///    字间空白不占推进距离——否则每个空格都会让光带「卡一下」。
/// 2. **羽化宽度**按字宽与时长自适应：慢字窄（边缘锐利），快字放宽（过渡可见）。
/// 3. **绘制**用 4 停渐变 `[已唱, 已唱, 未唱, 未唱]`，两个中间停点就是光带
///    的前后边缘，带内是线性斜坡。
///
/// 本文件只依赖 `dart:ui`（[Rect] / [Color]），不含 widget 依赖，便于单测。
library;

import 'dart:math' as math;
import 'dart:ui';

/// 扫光算法的可调常量（集中一处便于真机调参）。
///
/// 取值全部来自 md3Music `LyricSweepTuning`，注释里保留原始出处。
abstract final class LyricSweepTuning {
  /// 羽化基线 = 行高 × 该比例（md3Music `featherBaselineFactor`）。
  static const double featherBaselineFactor = 0.72;

  /// 羽化基线钳制下限（px）。
  static const double featherBaselineMin = 12;

  /// 羽化基线钳制上限（px）。
  static const double featherBaselineMax = 18;

  /// 慢字羽化系数：字宽 × 该值。
  static const double slowWidthFactor = 0.22;

  /// 慢字羽化下限（px）。
  static const double slowMin = 4;

  /// 慢字羽化上限（px）。
  static const double slowMax = 8;

  /// 速度映射下界（px/s）：低于等于该速度视为最慢。
  static const double speedLow = 12;

  /// 速度映射上界（px/s）：高于等于该速度视为最快。
  static const double speedHigh = 48;

  /// 羽化结果钳制下限系数：字号 × 该值。
  static const double resultMinFactor = 0.12;

  /// 羽化结果钳制上限系数：字号 × 该值。
  static const double resultMaxFactor = 1.2;
}

/// 行内的一段墨迹区间（行内 x 坐标，已排除字间空白）。
class LyricInkSpan {
  const LyricInkSpan(this.start, this.end);

  final double start;
  final double end;

  /// 墨迹宽度（`end - start`）。
  double get width => end - start;

  @override
  String toString() => 'LyricInkSpan($start, $end)';
}

/// 扫光前端沿「墨迹长度」推进的路径。
///
/// 与 md3Music `LyricSweepPath` 一致：
/// 1. 过滤非有限值 / `end <= start` 的区间，按 `start` 升序排序；
/// 2. 重叠或相接的区间合并；
/// 3. [totalInk] = 合并后各段长度之和（字间空白不计入）；
/// 4. [frontX] 按累计墨迹长度定位，**间隙处瞬时跨越**。
///
/// 一个实例建好即不可变，可在行绑定期构造一次后每帧复用。
class LyricSweepPath {
  LyricSweepPath(List<LyricInkSpan> spans) {
    final ordered =
        spans
            .where((s) => s.start.isFinite && s.end.isFinite && s.end > s.start)
            .toList()
          ..sort((a, b) => a.start.compareTo(b.start));
    // 合并重叠 / 相接区间：相接也合并是为了不出现零宽间隙。
    final merged = <LyricInkSpan>[];
    for (final span in ordered) {
      if (merged.isNotEmpty && span.start <= merged.last.end) {
        final previous = merged.removeLast();
        merged.add(
          LyricInkSpan(previous.start, math.max(previous.end, span.end)),
        );
      } else {
        merged.add(span);
      }
    }
    _starts = List<double>.filled(merged.length, 0);
    _ends = List<double>.filled(merged.length, 0);
    _inkEnds = List<double>.filled(merged.length, 0);
    var advance = 0.0;
    for (var i = 0; i < merged.length; i++) {
      advance += merged[i].end - merged[i].start;
      _starts[i] = merged[i].start;
      _ends[i] = merged[i].end;
      _inkEnds[i] = advance;
    }
    _totalInk = advance;
  }

  late final List<double> _starts;
  late final List<double> _ends;

  /// 第 i 段结束时的累计墨迹长度（含第 i 段）。
  late final List<double> _inkEnds;
  late final double _totalInk;

  /// 是否没有有效墨迹区间（空输入 / 全被过滤）。
  bool get isEmpty => _starts.isEmpty;

  /// 合并后墨迹总长（px）；字间空白不计入。
  double get totalInk => _totalInk;

  /// 合并后的区间数量（供测试断言）。
  int get spanCount => _starts.length;

  /// 把相位 `[0,1]` 映射成行内 x 坐标。
  ///
  /// 前端行程域外扩 `feather/2`，保证光带在行首尾能完整进出——起唱瞬间不会
  /// 「凭空半亮」，行末也不会「永远差一半没唱到」。
  double frontX(double phase, {required double feather}) {
    if (_starts.isEmpty) return 0;
    final directionPhase = phase.clamp(0.0, 1.0);
    final f = feather.isFinite ? feather : 0.0;
    final distance = (_totalInk + f) * directionPhase - f / 2;
    if (distance <= 0) return _starts.first + distance;
    if (distance >= _totalInk) return _ends.last + distance - _totalInk;
    // 二分找第一个「累计墨迹长度 > distance」的段。
    var low = 0;
    var high = _starts.length - 1;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (distance >= _inkEnds[mid]) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final previous = low == 0 ? 0.0 : _inkEnds[low - 1];
    return _starts[low] + distance - previous;
  }
}

/// 按字宽与时长算扫光羽化宽度（px）。
///
/// 语义：**慢/短音节收窄过渡带**（边缘更锐利、更贴近「扫光」观感），
/// **快字放宽到基线**以保证过渡可见。
///
/// 边界守卫：字宽非有限或 `<= 0`、时长 `<= 0` 时直接返回基线，
/// 绝不返回 0 / NaN——返回 0 会让渐变退化成硬边界，整行看起来还是「跳变」。
double sweepFeather({
  required double fontSize,
  required double rowHeightFactor,
  required double wordWidth,
  required Duration wordDuration,
}) {
  final baseline =
      (fontSize * rowHeightFactor * LyricSweepTuning.featherBaselineFactor)
          .clamp(
            LyricSweepTuning.featherBaselineMin,
            LyricSweepTuning.featherBaselineMax,
          )
          .toDouble();
  final durationUs = wordDuration.inMicroseconds.toDouble();
  if (!wordWidth.isFinite ||
      wordWidth <= 0 ||
      !durationUs.isFinite ||
      durationUs <= 0) {
    return baseline;
  }
  final slow = (wordWidth * LyricSweepTuning.slowWidthFactor)
      .clamp(
        LyricSweepTuning.slowMin,
        math.min(LyricSweepTuning.slowMax, baseline),
      )
      .toDouble();
  final speed = (wordWidth + baseline) * 1000000 / durationUs;
  final t =
      ((speed - LyricSweepTuning.speedLow) /
              (LyricSweepTuning.speedHigh - LyricSweepTuning.speedLow))
          .clamp(0.0, 1.0)
          .toDouble();
  // smoothstep：两端平缓、中间快，过渡带变化不会太突兀。
  final blend = t * t * (3 - 2 * t);
  final feather = slow + (baseline - slow) * blend;
  return feather
      .clamp(
        fontSize * LyricSweepTuning.resultMinFactor,
        fontSize * LyricSweepTuning.resultMaxFactor,
      )
      .toDouble();
}

/// 4 停渐变（等价 shader 里的逐像素 clamp 斜坡）。
///
/// `t0 = (front - feather/2 - rect.left) / rect.width`，
/// `t1 = (front + feather/2 - rect.left) / rect.width`，
/// `stops = [0, clamp01(t0), clamp01(t1), 1]`，
/// `colors = [active, active, inactive, inactive]`。
///
/// 退化返回 null（调用方走整行纯色，零额外开销）：
/// - 矩形宽度非有限或 `<= 0`；
/// - `front` / `feather` 非有限，或 `feather <= 0`；
/// - 整段矩形完全落在已播侧（`t1 <= 0`）或未播侧（`t0 >= 1`）——没有可见过渡带。
({List<double> stops, List<Color> colors})? sweepRampFor({
  required Rect rect,
  required double front,
  required double feather,
  required Color active,
  required Color inactive,
}) {
  if (!rect.width.isFinite || rect.width <= 0) return null;
  if (!front.isFinite || !feather.isFinite || feather <= 0) return null;
  final half = feather / 2;
  final t0 = ((front - half) - rect.left) / rect.width;
  final t1 = ((front + half) - rect.left) / rect.width;
  if (!t0.isFinite || !t1.isFinite) return null;
  if (t1 <= 0 || t0 >= 1) return null;
  return (
    stops: [
      0.0,
      t0.clamp(0.0, 1.0).toDouble(),
      t1.clamp(0.0, 1.0).toDouble(),
      1.0,
    ],
    colors: [active, active, inactive, inactive],
  );
}
