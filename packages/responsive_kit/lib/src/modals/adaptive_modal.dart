import '../context.dart';
import '../tier.dart';

import 'package:flutter/material.dart';

/// 桌面端（tablet / desktop / tv）弹层默认内容宽度。
const double _defaultDialogWidth = 480;

/// 右侧面板默认宽度。
const double _defaultPanelWidth = 420;

/// 弹层形态分支：mobile → 底部 sheet；tablet / desktop → 居中对话框；
/// tv → 居中对话框（预留：后期补方向键焦点管理与关闭后焦点还原）。
bool _usesBottomSheet(DeviceTier tier) => tier == DeviceTier.mobile;

/// 是否应跳过动画（系统「减少动画」开关）。
bool _reduced(BuildContext context) =>
    MediaQuery.maybeDisableAnimationsOf(context) ?? false;

/// 弹层内容区的标题栏（底部 sheet 与右侧面板共用）。
Widget _sheetTitle(BuildContext context, String title) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      title,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
  );
}

/// 统一的表单/内容弹层入口，按 `context.tier` 选择呈现方式。
///
/// - `mobile`：底部 sheet（恒 `isScrollControlled: true` + `showDragHandle: true` +
///   `useRootNavigator: true`）；
/// - `tablet` / `desktop`：居中 [AlertDialog]，内容固定宽度 [dialogWidth]（默认 480）；
/// - `tv`：居中对话框（预留，目前同 tablet/desktop）。
///
/// [body] 接收弹层自己的 `BuildContext`，内部用 `Navigator.pop(ctx, value)`
/// 返回结果；[actions] 同理用 builder 形式给出，保证两套形态都能正确关闭。
///
/// 滚动策略：[scrollable] 为 false（默认）时**不**再包一层滚动视口——调用方
/// 自己给 `ListView` / `SingleChildScrollView`（或短内容不需要滚动），避免
/// 列表套列表导致无限高度；为 true 时框架统一包 `SingleChildScrollView`，
/// 适合纯文本/少量固定控件的简单弹层。
///
/// [forceDialog] 为 true 时移动端也改用居中对话框（输入框超过 3 个的表单
/// 必须走页面或对话框，见 docs/responsive-ui-spec.md §6）。
///
/// [mobileHeightFactor] 可选：仅移动端底部 sheet 生效，把 body 高度限制为
/// 可用高度的该比例（如评论列表 0.72）；桌面/平板对话框不受影响。
///
/// [maxHeightFactor] 可选：**上限**语义——内容短时按内容高度收缩，超过可用
/// 高度该比例时才封顶并在内部滚动（适合选项列表、队列等长度不定的弹层）。
/// 移动端底部 sheet 与桌面居中对话框都生效；[showAdaptivePanel] 的桌面
/// 右侧面板仍铺满高度，不受影响。
Future<T?> showAdaptiveModal<T>({
  required BuildContext context,
  required String title,
  WidgetBuilder? body,
  List<Widget> Function(BuildContext context)? actions,
  double dialogWidth = _defaultDialogWidth,
  bool forceDialog = false,
  bool scrollable = false,
  double? mobileHeightFactor,
  double? maxHeightFactor,
}) {
  final tier = context.tier;

  if (!_usesBottomSheet(tier) || forceDialog) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      builder: (ctx) {
        Widget? content = body == null
            ? null
            : SizedBox(
                // 固定内容宽度：AlertDialog 的 IntrinsicWidth 会向下询问子节点
                // intrinsic 宽度，而滚动视口不支持该查询；紧宽度在这层短路。
                width: dialogWidth,
                child: scrollable
                    ? SingleChildScrollView(child: body(ctx))
                    : body(ctx),
              );
        if (content != null && maxHeightFactor != null) {
          content = ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * maxHeightFactor,
            ),
            child: content,
          );
        }
        return AlertDialog(
          title: title.isEmpty ? null : Text(title),
          content: content,
          actions: actions?.call(ctx),
        );
      },
    );
  }

  return showModalBottomSheet<T>(
    context: context,
    // 盖住外壳浮层，必须走根 Navigator。
    useRootNavigator: true,
    // 恒为 true：默认 false 时 sheet 最大高度只有屏幕的 9/16，键盘弹起就溢出。
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (title.isNotEmpty) _sheetTitle(ctx, title),
              if (body != null)
                Flexible(
                  child: _sheetBody(
                    ctx,
                    body,
                    scrollable,
                    mobileHeightFactor,
                    maxHeightFactor,
                  ),
                ),
              if (actions != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (final (i, action) in actions(ctx).indexed) ...[
                        if (i > 0) const SizedBox(width: 8),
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

/// 自定义内容弹层入口：按 `context.tier` 选择呈现方式，但不套标题栏与固定宽度。
///
/// - `mobile`（且 `forceDialog` 为 false）：底部可滚动 sheet；
/// - 其余 tier 或 `forceDialog` 为 true：居中 [Dialog]。
///
/// [maxHeightFactor] 为上限语义：移动端底部 sheet 与桌面居中对话框都生效
/// （内容短时按内容高度收缩，超过可用高度该比例才封顶）。
///
/// 应用层 `showAppCustomDialog` 只是本函数的薄封装。
Future<T?> showAdaptiveCustomDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  bool forceDialog = false,
  double? maxHeightFactor,
}) {
  final compact = context.tier == DeviceTier.mobile;
  if (!compact || forceDialog) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: barrierDismissible,
      builder: (ctx) {
        final content = builder(ctx);
        if (maxHeightFactor == null) return content;
        // 对话框路由给 builder 的是整屏紧约束，直接套 ConstrainedBox 会被
        // 父级 minHeight 顶满；先 Align 放松再封顶，同时保持居中。
        return Align(
          alignment: Alignment.center,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * maxHeightFactor,
            ),
            child: content,
          ),
        );
      },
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
      child: _capHeight(builder(ctx), maxHeightFactor),
    ),
  );
}

/// 底部 sheet 的内容区：按需包滚动视口、按比例限制高度（仅移动端）。
Widget _sheetBody(
  BuildContext ctx,
  WidgetBuilder body,
  bool scrollable,
  double? heightFactor,
  double? maxHeightFactor,
) {
  Widget child = scrollable
      ? SingleChildScrollView(child: body(ctx))
      : body(ctx);
  if (heightFactor != null) {
    child = FractionallySizedBox(
      heightFactor: heightFactor,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
  if (maxHeightFactor != null) {
    child = _capHeight(child, maxHeightFactor);
  }
  return child;
}

/// 上限语义的高度约束：内容短时按内容高度，超出可用高度 × [factor] 才封顶。
Widget _capHeight(Widget child, double? factor) {
  if (factor == null) return child;
  return LayoutBuilder(
    builder: (context, constraints) {
      if (!constraints.hasBoundedHeight) return child;
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: constraints.maxHeight * factor),
        child: child,
      );
    },
  );
}

/// 二次确认弹层，返回是否确认；危险操作 [danger] 为 true 时确认按钮走 error 色。
Future<bool> showAdaptiveConfirm({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = '确定',
  String cancelLabel = '取消',
  bool danger = false,
  double dialogWidth = _defaultDialogWidth,
  bool forceDialog = false,
}) async {
  final confirmed = await showAdaptiveModal<bool>(
    context: context,
    title: title,
    dialogWidth: dialogWidth,
    forceDialog: forceDialog,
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

/// 单选列表选项。
@immutable
class AdaptiveSelectionOption<T> {
  const AdaptiveSelectionOption({
    required this.value,
    required this.label,
    this.icon,
  });

  final T value;
  final String label;
  final IconData? icon;
}

/// 单选列表弹层：mobile 底部 sheet、tablet/desktop 居中对话框。
///
/// [description] 可选说明文字，显示在标题与选项之间。
Future<T?> showAdaptiveSelection<T>({
  required BuildContext context,
  required String title,
  required List<AdaptiveSelectionOption<T>> options,
  T? current,
  String? description,
  double dialogWidth = _defaultDialogWidth,
  bool forceDialog = false,
  double? maxHeightFactor,
}) {
  Widget list(BuildContext ctx) => RadioGroup<T>(
    groupValue: current,
    onChanged: (value) => Navigator.pop(ctx, value),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final option in options)
          RadioListTile<T>(
            value: option.value,
            title: Text(option.label),
            secondary: option.icon == null ? null : Icon(option.icon),
          ),
      ],
    ),
  );

  Widget? hint(BuildContext ctx) => description == null
      ? null
      : Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Text(
            description,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
        );

  return showAdaptiveModal<T>(
    context: context,
    title: title,
    dialogWidth: dialogWidth,
    forceDialog: forceDialog,
    maxHeightFactor: maxHeightFactor,
    body: (ctx) => SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [hint(ctx) ?? const SizedBox.shrink(), list(ctx)],
      ),
    ),
  );
}

/// 长内容弹层：tablet / desktop 用右侧面板（贴右、全高、宽默认 420），
/// mobile 仍用底部 sheet，tv 用居中对话框（预留）。
///
/// [transitionDuration] 由宿主传入动效令牌（框架不依赖应用层令牌）；
/// 系统开启「减少动画」时直接跳过过渡。
Future<T?> showAdaptivePanel<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder body,
  double width = _defaultPanelWidth,
  Duration transitionDuration = const Duration(milliseconds: 220),
  double? mobileHeightFactor,
  double? maxHeightFactor,
}) {
  final tier = context.tier;
  if (_usesBottomSheet(tier)) {
    return showAdaptiveModal<T>(
      context: context,
      title: title,
      body: body,
      mobileHeightFactor: mobileHeightFactor,
      maxHeightFactor: maxHeightFactor,
    );
  }
  if (tier == DeviceTier.tv) {
    // tv 预留：当前走居中对话框，后期补焦点管理。
    return showAdaptiveModal<T>(
      context: context,
      title: title,
      body: body,
      maxHeightFactor: maxHeightFactor,
    );
  }

  final scheme = Theme.of(context).colorScheme;
  final effectiveDuration = _reduced(context)
      ? Duration.zero
      : transitionDuration;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: title,
    barrierColor: Colors.black54,
    transitionDuration: effectiveDuration,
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
                  padding: const EdgeInsets.fromLTRB(24, 12, 8, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: 16,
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
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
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
      if (_reduced(ctx)) return child;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      );
    },
  );
}
