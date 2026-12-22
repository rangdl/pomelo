/// 零业务依赖的响应式框架核心：设备分级（DeviceTier）+ 宽度断点（WidthBand）。
///
/// 布局看宽度，交互看设备；所有判定为纯函数，可经 `ResponsiveScope` 覆盖测试。
library;

export 'src/band.dart';
export 'src/config.dart';
export 'src/context.dart';
export 'src/focus/focus_highlight.dart';
export 'src/insets/adaptive_insets.dart';
export 'src/insets/side_insets.dart';
export 'src/layout/column_plan.dart';
export 'src/modals/adaptive_modal.dart';
export 'src/scope.dart';
export 'src/tier.dart';
export 'src/widgets/adaptive_grid.dart';
export 'src/widgets/band_builder.dart';
export 'src/widgets/content_frame.dart';
export 'src/widgets/responsive_builder.dart';
export 'src/widgets/responsive_value.dart';
export 'src/widgets/tier_builder.dart';
