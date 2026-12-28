import 'package:flutter/material.dart';

import '../responsive/app_responsive.dart';
import '../ui/motion.dart';
import '../ui/tokens.dart';

/// 桌面端弹窗内容宽度：紧约束，让 [AlertDialog] 的 intrinsic 查询不再向下穿透。
const double _desktopContentWidth = AppLayout.modalWidthDesktop;

/// 全应用统一的弹层入口：实际形态与行为由框架 `showAdaptiveModal` 决定
/// （mobile 底部 sheet、tablet/desktop 居中对话框、宽度走
/// [AppLayout.modalWidthDesktop]）。本文件只做「宿主令牌 → 框架参数」的薄封装。
///
/// - [body] 内容（接收弹层自己的 context，便于内部 `Navigator.pop(ctx, value)`）；
///   调用方自己给可滚动容器（`ListView` / `SingleChildScrollView`），框架默认
///   不再额外包滚动视口，避免列表套列表；
/// - [actions] 用 builder 形式给出，移动端与桌面端都能正确关闭；
/// - [forceCenter] 移动端也改用居中对话框。**输入框超过 3 个的表单必须传
///   true**（见下方规则），否则键盘弹起后底部弹层可用高度不够，输入框会被
///   挤到屏幕外；
/// - [scrollable] 是否由框架统一包 `SingleChildScrollView`。调用方自带滚动
///   容器或短内容保持默认 `false`；纯文本/简单控件的长内容可传 `true`。
/// - [maxHeightFactor] 可选：内容高度上限（占可用高度比例），内容短时
///   仍按内容高度收缩；移动端底部 sheet 与桌面居中对话框都生效。
///
/// ## 输入框数量规则
///
/// 弹层里 **≤ 3 个输入框**：正常走本入口（移动端底部弹出）。
/// 弹层里 **> 3 个输入框**：不要用弹层，改为独立子页面——表单一旦变长，
/// 底部弹层配键盘既难受又容易溢出，而且提交/取消的语义也更适合页面级返回。
/// 动态生成输入框的（数量由插件/数据决定）一律按子页面处理。
Future<T?> showAppModal<T>({
  required BuildContext context,
  required String title,
  WidgetBuilder? body,
  List<Widget> Function(BuildContext context)? actions,
  bool scrollable = false,
  bool forceCenter = false,
  double? maxHeightFactor,
}) {
  return showAdaptiveModal<T>(
    context: context,
    title: title,
    body: body,
    actions: actions,
    dialogWidth: _desktopContentWidth,
    forceDialog: forceCenter,
    scrollable: scrollable,
    maxHeightFactor: maxHeightFactor,
  );
}

/// 内容自带完整布局的复杂弹层：行为与 [showAppModal] 一致按窗口分级分流
/// （移动端底部可滚动弹层、桌面端居中对话框），但不套 AlertDialog 的标题栏
/// 与固定宽度，适合歌词选择这类需要自定义顶栏/分栏的弹层。
///
/// 薄封装：实际形态由框架 `showAdaptiveCustomDialog` 决定；[forceCenter]
/// 为 true 时移动端也改用居中对话框。
Future<T?> showAppCustomDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  bool forceCenter = false,
  double? maxHeightFactor,
}) {
  return showAdaptiveCustomDialog<T>(
    context: context,
    builder: builder,
    barrierDismissible: barrierDismissible,
    forceDialog: forceCenter,
    maxHeightFactor: maxHeightFactor,
  );
}

/// 长内容弹层（播放队列、评论等）：实际形态由框架 `showAdaptivePanel` 决定
/// —— 平板/桌面为右侧滑出面板（贴右、占满高度、宽 [AppLayout.panelWidthDesktop]），
/// 移动端为底部 sheet，tv 为居中对话框。调用方不再自行判断 `tier`。
///
/// [mobileHeightFactor] 可选：仅移动端 sheet 把内容高度限制为可用高度的该比例
/// （如评论列表传 [AppLayout.mobileListSheetHeightFactor]），桌面面板不受影响。
/// [maxHeightFactor] 可选：上限语义，对移动端 sheet 与 tv 对话框生效（内容短时
/// 按内容高度）；桌面右侧面板仍铺满高度。
///
/// 过渡时长由宿主动效令牌给出；系统开启「减少动画」时框架直接跳过过渡。
Future<T?> showAppPanel<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder body,
  double width = AppLayout.panelWidthDesktop,
  double? mobileHeightFactor,
  double? maxHeightFactor,
}) {
  return showAdaptivePanel<T>(
    context: context,
    title: title,
    body: body,
    width: width,
    transitionDuration: AppMotion.of(context, AppMotion.sheetIn),
    mobileHeightFactor: mobileHeightFactor,
    maxHeightFactor: maxHeightFactor,
  );
}

/// 旧名兼容别名：改用 [showAppPanel]（内部同样委托框架 `showAdaptivePanel`，
/// 自动按 `DeviceTier` 分流）。保留一个版本，新代码不要再用。
@Deprecated('改用 showAppPanel：内部委托框架 showAdaptivePanel，自动按 tier 分流。')
Future<T?> showRightPanel<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder body,
  double width = AppLayout.panelWidthDesktop,
}) {
  return showAppPanel<T>(
    context: context,
    title: title,
    body: body,
    width: width,
  );
}

/// 二次确认弹层（破坏性操作走 error 色）。返回是否确认。
///
/// 薄封装：实际形态由框架 `showAdaptiveConfirm` 决定。
Future<bool> showAppConfirm({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = '确定',
  String cancelLabel = '取消',
  bool danger = false,
}) {
  return showAdaptiveConfirm(
    context: context,
    title: title,
    message: message,
    confirmLabel: confirmLabel,
    cancelLabel: cancelLabel,
    danger: danger,
    dialogWidth: _desktopContentWidth,
  );
}
