/// 宽度断点档位：决定布局粒度（列数、限宽、单双栏、折叠侧栏、间距）。
enum WidthBand { xs, sm, md, lg }

/// 断点阈值（逻辑像素）。可经 `ResponsiveConfig` 在应用初始化时覆盖。
class ResponsiveBreakpoints {
  const ResponsiveBreakpoints({this.sm = 600, this.md = 840, this.lg = 1200});

  final double sm;
  final double md;
  final double lg;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResponsiveBreakpoints &&
          other.sm == sm &&
          other.md == md &&
          other.lg == lg;

  @override
  int get hashCode => Object.hash(sm, md, lg);

  @override
  String toString() => 'ResponsiveBreakpoints(sm: $sm, md: $md, lg: $lg)';
}

/// 按宽度落档：`< sm` → xs，`< md` → sm，`< lg` → md，其余 lg。
WidthBand resolveBand(double width, ResponsiveBreakpoints bp) {
  if (width < bp.sm) return WidthBand.xs;
  if (width < bp.md) return WidthBand.sm;
  if (width < bp.lg) return WidthBand.md;
  return WidthBand.lg;
}
