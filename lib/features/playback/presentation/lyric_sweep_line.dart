import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../shared/ui/tokens.dart';
import '../data/lrc_parser.dart';
import '../domain/lyric_sweep.dart';

/// 逐字扫光歌词行。
///
/// 用 [CustomPaint] 自己排版而不是 `Text.rich` + 逐字着色——逐字着色只能
/// 「到点变色」，扫光需要按字的**真实宽度**算出光带位置，并给整行铺一条
/// 渐变。所以这里用 [TextPainter] 量宽度、用画布画：
///
/// 1. 先用 [TextPainter] 测出每个字的墨迹区间（`getBoxesForSelection`）；
/// 2. 按「已唱字墨迹长 + 当前字内进度 × 当前字墨迹长」算相位；
/// 3. 相位经 [LyricSweepPath] 映射成行内 x（字间空白瞬时跨越）；
/// 4. 用 4 停 [LinearGradient] + [BlendMode.modulate] 给白色字形上色，
///    渐变中间两个停点就是光带前后边缘。
///
/// 这样效果与 md3Music 一致：字是「渐亮」而不是「跳变」。
class LyricSweepLine extends StatelessWidget {
  const LyricSweepLine({
    super.key,
    required this.line,
    required this.position,
    required this.style,
    this.textAlign = TextAlign.center,
    this.sungColor = AppOverlay.onMediaHigh,
    this.unsungColor = AppOverlay.onMediaDisabled,
  });

  /// 逐字时间轴已经解析好的行。
  final LyricLine line;

  /// 已扣除用户偏移的播放位置。
  final Duration position;

  final TextStyle style;
  final TextAlign textAlign;

  /// 已唱字与未唱字的颜色。
  final Color sungColor;
  final Color unsungColor;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // 用 TextPainter 先量出这一行的实际宽度，再按对齐方式把它放进
        // 可用宽度里。CustomPaint 默认铺满约束，不这样对齐的话整行会贴左。
        final measure = TextPainter(
          text: TextSpan(text: line.text, style: style),
          textDirection: TextDirection.ltr,
          textAlign: textAlign,
          maxLines: null,
        )..layout(maxWidth: constraints.maxWidth);
        final size = Size(
          math.min(measure.size.width, constraints.maxWidth),
          measure.size.height,
        );
        return Align(
          alignment: textAlign == TextAlign.left
              ? Alignment.centerLeft
              : textAlign == TextAlign.right
              ? Alignment.centerRight
              : Alignment.center,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: CustomPaint(
              painter: _SweepPainter(
                line: line,
                position: position,
                style: style,
                textAlign: textAlign,
                sungColor: sungColor,
                unsungColor: unsungColor,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SweepPainter extends CustomPainter {
  _SweepPainter({
    required this.line,
    required this.position,
    required this.style,
    required this.textAlign,
    required this.sungColor,
    required this.unsungColor,
  });

  final LyricLine line;
  final Duration position;
  final TextStyle style;
  final TextAlign textAlign;
  final Color sungColor;
  final Color unsungColor;

  /// 排版与区间测量结果，同一个字号下可以复用。
  ///
  /// 每帧重新 layout 会让滚动时明显掉帧——`TextPainter.layout` 不便宜，
  /// 而且这里每行都要调一次 `getBoxesForSelection`。
  _LineLayout? _layout;
  String? _layoutKey;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || line.words.isEmpty) return;
    final layout = _ensureLayout(size.width);
    if (layout == null) return;

    final words = line.words;
    // 找当前正在唱的字与字内进度。
    var currentIndex = -1;
    var intraProgress = 0.0;
    for (var i = 0; i < words.length; i++) {
      final start = words[i].time;
      final duration = _durationOf(i);
      if (position >= start &&
          (duration <= Duration.zero || position < start + duration)) {
        currentIndex = i;
        intraProgress = duration > Duration.zero
            ? (position - start).inMicroseconds / duration.inMicroseconds
            : 1.0;
        break;
      }
    }
    // 整行都唱完：光带推到行末之外，全行亮。
    if (currentIndex < 0) {
      final lastEnd = _endOfLastWord();
      if (position >= lastEnd) {
        _drawSolid(canvas, layout, sungColor);
        return;
      }
      // 还没开始：全行暗。
      if (position < words.first.time) {
        _drawSolid(canvas, layout, unsungColor);
        return;
      }
      // 落在两个字之间的空隙：取下一个未唱字，进度 0。
      currentIndex = words.indexWhere((w) => position < w.time);
      if (currentIndex < 0) {
        _drawSolid(canvas, layout, sungColor);
        return;
      }
      intraProgress = 0;
    }

    final feather = sweepFeather(
      fontSize: style.fontSize ?? 16,
      rowHeightFactor: style.height ?? 1.3,
      wordWidth: layout.inkSpans[currentIndex].width,
      wordDuration: _durationOf(currentIndex),
    );

    // 相位 = （已过字墨迹长 + 当前字内进度 × 当前字墨迹长）÷ 总墨迹长。
    var inkBefore = 0.0;
    for (var i = 0; i < currentIndex; i++) {
      final w = layout.inkSpans[i].width;
      if (w > 0) inkBefore += w;
    }
    final currentInk = layout.inkSpans[currentIndex].width;
    final totalInk = layout.sweepPath.totalInk;
    if (totalInk <= 0) {
      _drawSolid(canvas, layout, sungColor);
      return;
    }
    final phase =
        ((inkBefore + currentInk * intraProgress.clamp(0.0, 1.0)) / totalInk)
            .clamp(0.0, 1.0)
            .toDouble();
    final front = layout.sweepPath.frontX(phase, feather: feather);

    // 整行铺渐变：白色字形 + modulate 上色。
    final ramp = sweepRampFor(
      rect: Offset.zero & layout.size,
      front: front,
      feather: feather,
      active: sungColor,
      inactive: unsungColor,
    );
    if (ramp == null) {
      // 光带完全在行外：整行单色。
      final solid = front <= 0 ? unsungColor : sungColor;
      _drawSolid(canvas, layout, solid);
      return;
    }

    // 先画白色字形，再用渐变 modulate 着色。
    // saveLayer 是必需的不然 modulate 会作用到已经画好的背景上。
    canvas.saveLayer(Offset.zero & layout.size, Paint());
    final whitePainter = layout.whitePainter;
    whitePainter.paint(canvas, Offset.zero);

    final shaderPaint = Paint()
      ..blendMode = BlendMode.modulate
      ..shader = LinearGradient(
        colors: ramp.colors,
        stops: ramp.stops,
      ).createShader(Offset.zero & layout.size);
    canvas.drawRect(Offset.zero & layout.size, shaderPaint);
    canvas.restore();
  }

  void _drawSolid(Canvas canvas, _LineLayout layout, Color color) {
    // 单色时用缓存好的彩色 painter，避免每帧重新 layout。
    final painter = layout.painterFor(color);
    painter.paint(canvas, Offset.zero);
  }

  Duration _durationOf(int index) {
    final word = line.words[index];
    if (word.duration > Duration.zero) return word.duration;
    // 走到这里说明解析层也没拿到时长：老插件、手写增强 LRC，或行末字。
    //
    // 回退顺序：
    // 1. 到下一个字起点的距离——对中间字是合理近似；
    // 2. 最后一个字没有下一个字，取这一行里其他字时长的中位数，
    //    比写死 300ms 贴近实际（写死会让长音提前唱完，光带拖在后面）；
    // 3. 整行只有一个字时再用 300ms。
    final next = index + 1 < line.words.length
        ? line.words[index + 1].time
        : null;
    if (next != null) {
      final d = next - word.time;
      if (d > Duration.zero) return d;
    }
    final known = <int>[
      for (final w in line.words)
        if (w.duration.inMilliseconds > 0) w.duration.inMilliseconds,
    ];
    if (known.isNotEmpty) {
      known.sort();
      return Duration(milliseconds: known[known.length ~/ 2]);
    }
    return const Duration(milliseconds: 300);
  }

  Duration _endOfLastWord() {
    final last = line.words.length - 1;
    return line.words[last].time + _durationOf(last);
  }

  _LineLayout? _ensureLayout(double maxWidth) {
    final key =
        '${line.text}|$maxWidth|${style.fontSize}|${style.height}|$textAlign';
    if (_layoutKey == key && _layout != null) return _layout;
    final layout = _LineLayout.build(
      line: line,
      style: style,
      maxWidth: maxWidth,
      textAlign: textAlign,
    );
    _layoutKey = key;
    _layout = layout;
    return layout;
  }

  @override
  bool shouldRepaint(covariant _SweepPainter oldDelegate) {
    return oldDelegate.position != position ||
        oldDelegate.line != line ||
        oldDelegate.style != style ||
        oldDelegate.sungColor != sungColor ||
        oldDelegate.unsungColor != unsungColor;
  }
}

/// 一行的排版结果：文字尺寸、每字墨迹区间、扫光路径。
class _LineLayout {
  _LineLayout._({
    required this.size,
    required this.whitePainter,
    required this.inkSpans,
    required this.sweepPath,
    required this.fallbackColor,
  });

  final Size size;

  /// 白色字形的 painter（扫光时用它当占位，再由渐变上色）。
  final TextPainter whitePainter;

  /// 每个字的墨迹区间（行内 x 坐标）。
  final List<LyricInkSpan> inkSpans;

  final LyricSweepPath sweepPath;

  /// 单色绘制时退回用的颜色（字本身在这里是无色的）。
  final Color fallbackColor;

  /// 单色 painter 缓存：`color -> painter`。
  ///
  /// 单色路径每帧都要用，不缓存的话每次 `paint` 都会重新 layout 一遍。
  final Map<int, TextPainter> _solids = {};

  /// 按指定颜色缓存一个 painter。
  ///
  /// 单色路径每帧都要用，不缓存的话每次 `paint` 都会重新 layout 一遍。
  /// 注意 `TextStyle` 里 `color` 与 `foreground` 互斥（`color` 只是
  /// `foreground` 的简写），同时给会触发断言，所以这里只设 `color`。
  TextPainter painterFor(Color color) {
    final key = color.toARGB32();
    final cached = _solids[key];
    if (cached != null) return cached;
    final base = whitePainter.text?.style ?? const TextStyle();
    final painter = TextPainter(
      text: TextSpan(
        text: whitePainter.text?.toPlainText() ?? '',
        style: base.copyWith(color: color),
      ),
      textDirection: TextDirection.ltr,
      textAlign: whitePainter.textAlign,
      maxLines: null,
    )..layout(maxWidth: size.width);
    _solids[key] = painter;
    return painter;
  }

  static _LineLayout? build({
    required LyricLine line,
    required TextStyle style,
    required double maxWidth,
    required TextAlign textAlign,
  }) {
    if (line.words.isEmpty) return null;
    final text = line.text.isEmpty ? '♪' : line.text;
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: style.copyWith(color: AppOverlay.onMediaHigh),
      ),
      textDirection: TextDirection.ltr,
      textAlign: textAlign,
      maxLines: null,
    )..layout(maxWidth: maxWidth);

    // 每个字的墨迹区间：按累积字符偏移逐字取 box。
    // 空白（空格等）不产生 box，自然被排除——扫光不该为空格停留。
    final spans = <LyricInkSpan>[];
    var offset = 0;
    for (final word in line.words) {
      final start = offset;
      final end = offset + word.text.length;
      offset = end;
      if (end <= start) {
        spans.add(const LyricInkSpan(0, 0));
        continue;
      }
      final boxes = painter.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      );
      if (boxes.isEmpty) {
        spans.add(const LyricInkSpan(0, 0));
        continue;
      }
      // 一个字在折行时可能跨多个 box：首个左侧到末个右侧。
      var left = boxes.first.left;
      var right = boxes.first.right;
      for (final box in boxes.skip(1)) {
        left = left < box.left ? left : box.left;
        right = right > box.right ? right : box.right;
      }
      spans.add(LyricInkSpan(left, right));
    }

    return _LineLayout._(
      size: painter.size,
      whitePainter: painter,
      inkSpans: spans,
      sweepPath: LyricSweepPath(spans),
      fallbackColor: AppOverlay.onMediaHigh,
    );
  }
}
