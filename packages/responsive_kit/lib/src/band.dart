/// 宽度断点档位：决定布局粒度（列数、限宽、单双栏、折叠侧栏、间距）。
enum WidthBand { xs, sm, md, lg }

/// 断点阈值（逻辑像素）。可经 `ResponsiveConfig` 在应用初始化时覆盖。
class ResponsiveBreakpoints {
  const ResponsiveBreakpoints({
    this.sm = 600,
    this.md = 840,
    this.lg = 1200,
    this.compactHeight = 480,
  });

  final double sm;
  final double md;
  final double lg;

  /// 紧凑高度阈值：窗口高度低于该值时直接降为 `xs`（如手机横屏 915×412）。
  final double compactHeight;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResponsiveBreakpoints &&
          other.sm == sm &&
          other.md == md &&
          other.lg == lg &&
          other.compactHeight == compactHeight;

  @override
  int get hashCode => Object.hash(sm, md, lg, compactHeight);

  @override
  String toString() =>
      'ResponsiveBreakpoints(sm: $sm, md: $md, lg: $lg, '
      'compactHeight: $compactHeight)';
}

/// 按宽高落档：
/// - `height < bp.compactHeight` → `xs`（高度不足时强制单栏）；
/// - 否则按宽度：`< sm` → xs，`< md` → sm，`< lg` → md，其余 lg。
///
/// [height] 默认 `double.infinity`，保持只传宽度的旧调用兼容。
WidthBand resolveBand(
  double width,
  ResponsiveBreakpoints bp, {
  double height = double.infinity,
}) {
  if (height < bp.compactHeight) return WidthBand.xs;
  if (width < bp.sm) return WidthBand.xs;
  if (width < bp.md) return WidthBand.sm;
  if (width < bp.lg) return WidthBand.md;
  return WidthBand.lg;
}
