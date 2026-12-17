import '../context.dart';

import 'package:flutter/widgets.dart';

/// 居中限宽容器：超宽窗口下的列表/表单内容套它，避免行宽无限拉伸。
///
/// [maxWidth] 为 null 时按当前 `context.band` 取 `ResponsiveConfig.contentMaxWidth`
/// （xs 满宽为 `double.infinity`，sm 720，md/lg 960）；传入具体值时以传入为准。
class ContentFrame extends StatelessWidget {
  const ContentFrame({super.key, this.maxWidth, required this.child});

  final double? maxWidth;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final max =
        maxWidth ?? context.responsiveConfig.contentMaxWidth(context.band);
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: max),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }
}
