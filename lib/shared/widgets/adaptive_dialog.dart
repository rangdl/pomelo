import 'package:flutter/material.dart';

import '../responsive/app_responsive.dart';
import '../ui/tokens.dart';

/// 桌面端弹窗内容宽度：紧约束，让 [AlertDialog] 的 intrinsic 查询不再向下穿透。
const double _desktopContentWidth = AppLayout.modalWidthDesktop;

/// 全应用统一的弹层入口：移动端从底部弹出（带拖拽条，单手可达），
/// 平板/桌面以居中对话框呈现。
///
/// - [body] 内容（接收弹层自己的 context，便于内部 `Navigator.pop(ctx, value)`）；
///   注意桌面端用 [AlertDialog] 呈现，它会对 content 做 intrinsic 宽度查询，
///   而 `ListView`/`ReorderableListView` 等滚动视口不支持该查询。桌面端这里
///   会统一给 content 套固定宽度来短路该查询，移动端不做宽度限制；
/// - [actions] 用 builder 形式给出，移动端与桌面端都能正确关闭；
/// - [forceCenter] 移动端也改用居中对话框。**输入框超过 3 个的表单必须传
///   true**（见下方规则），否则键盘弹起后底部弹层可用高度不够，输入框会被
///   挤到屏幕外；
/// - [isScrollControlled] 已废弃：移动端弹层现在恒为 true（键盘避让需要
///   整屏可用高度），传了也不再生效，保留参数只为不改动既有调用点。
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
  bool? isScrollControlled,
  bool forceCenter = false,
}) {
  final compact = context.tier == DeviceTier.mobile;

  if (!compact || forceCenter) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        // 固定内容宽度：AlertDialog 的 IntrinsicWidth 会逐层询问子节点的
        // intrinsic 宽度，而列表/滚动视口不支持该查询、会直接抛异常。
        // 紧宽度约束让该查询在这一层就得到答案，不再向下穿透。
        content: body == null
            ? null
            : SizedBox(width: _desktopContentWidth, child: body(ctx)),
        actions: actions?.call(ctx),
      ),
    );
  }

  return showModalBottomSheet<T>(
    context: context,
    // 弹层要盖住外壳的迷你播放胶囊与底部导航，必须走根 Navigator。
    useRootNavigator: true,
    // 必须恒为 true：默认 false 时 sheet 最大高度只有屏幕的 9/16，
    // 键盘再占去下半屏就一定会溢出（这就是输入框被压扁的根因）。
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (ctx) => Padding(
      // Flutter 的标准键盘避让：把 viewInsets.bottom（键盘高度）转成
      // 底部 padding，弹层整体被顶到键盘上方。配合上面的
      // isScrollControlled=true，sheet 有整屏可用高度，内容不会溢出。
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            0,
            AppSpacing.xl,
            AppSpacing.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: Text(
                  title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: AppText.heading,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              // 弹层变高（固定高度的队列/评论列表）时允许收缩并滚动。
              if (body != null) Flexible(child: body(ctx)),
              if (actions != null)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.md),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (final (i, action) in actions(ctx).indexed) ...[
                        if (i > 0) const SizedBox(width: AppSpacing.sm),
                        action,
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 内容自带完整布局的复杂弹层：行为与 [showAppModal] 一致按窗口分级分流
/// （移动端底部可滚动弹层、桌面端居中对话框），但不套 AlertDialog 的标题栏
/// 与固定宽度，适合歌词选择这类需要自定义顶栏/分栏的弹层。
Future<T?> showAppCustomDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  bool forceCenter = false,
}) {
  final compact = context.tier == DeviceTier.mobile;
  if (!compact || forceCenter) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: barrierDismissible,
      builder: builder,
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    isDismissible: barrierDismissible,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: builder(ctx),
    ),
  );
}

/// 桌面端右侧滑出面板（播放队列、评论等）。
///
/// 面板贴右侧、占满窗口高度，适合承载长列表；移动端仍使用
/// [showAppModal] 的底部弹层。
Future<T?> showRightPanel<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder body,
  double width = AppLayout.panelWidthDesktop,
}) {
  final scheme = Theme.of(context).colorScheme;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: title,
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (ctx, animation, secondaryAnimation) => Align(
      alignment: Alignment.centerRight,
      child: Material(
        color: scheme.surface,
        child: SizedBox(
          width: width,
          height: double.infinity,
          child: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.xl,
                    AppSpacing.md,
                    AppSpacing.sm,
                    AppSpacing.xs,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: AppText.heading,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.pop(ctx),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.xl,
                      0,
                      AppSpacing.xl,
                      AppSpacing.lg,
                    ),
                    child: body(ctx),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (ctx, animation, secondaryAnimation, child) {
      final curve = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curve),
        child: child,
      );
    },
  );
}

/// 二次确认弹层（破坏性操作走 error 色）。返回是否确认。
Future<bool> showAppConfirm({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = '确定',
  String cancelLabel = '取消',
  bool danger = false,
}) async {
  final confirmed = await showAppModal<bool>(
    context: context,
    title: title,
    body: (ctx) => Text(message),
    actions: (ctx) {
      final scheme = Theme.of(ctx).colorScheme;
      return [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(cancelLabel),
        ),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                )
              : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(confirmLabel),
        ),
      ];
    },
  );
  return confirmed ?? false;
}
