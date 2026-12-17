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

/// 把可能带滚动视口的内容包成可滚动形态，保证移动端弹层恒可滚动。
///
/// 调用方如果已经给了可滚动容器（`ListView`、`SingleChildScrollView`、
/// `Column` 内含 `Expanded`/`Flexible` 等），不能再套一层无限高度约束会
/// 冲突的滚动视口；这里用 `SingleChildScrollView` 只包**非滚动**内容。
/// 判断方式是保守的：`Column(mainAxisSize: min)`、`Text`、`TextField`、
/// `Wrap`、`Row` 等常见弹层内容都是非滚动。
Widget _scrollable(Widget child) {
  return SingleChildScrollView(child: child);
}

/// 弹层内容区的标题栏（底部 sheet 与右侧面板共用）。
Widget _sheetTitle(BuildContext context, String title) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      title,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
    ),
  );
}

/// 统一的表单/内容弹层入口，按 `context.tier` 选择呈现方式。
///
/// - `mobile`：底部 sheet（恒 `isScrollControlled: true` + `showDragHandle: true` +
///   `useRootNavigator: true`，内容可滚动）；
/// - `tablet` / `desktop`：居中 [AlertDialog]，内容固定宽度 [dialogWidth]（默认 480）；
/// - `tv`：居中对话框（预留，目前同 tablet/desktop）。
///
/// [body] 接收弹层自己的 `BuildContext`，内部用 `Navigator.pop(ctx, value)`
/// 返回结果；[actions] 同理用 builder 形式给出，保证两套形态都能正确关闭。
Future<T?> showAdaptiveModal<T>({
  required BuildContext context,
  required String title,
  WidgetBuilder? body,
  List<Widget> Function(BuildContext context)? actions,
  double dialogWidth = _defaultDialogWidth,
}) {
  final tier = context.tier;

  if (!_usesBottomSheet(tier)) {
    return showDialog<T>(
      context: context,
      useRootNavigator: true,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        // 固定内容宽度：AlertDialog 的 IntrinsicWidth 会向下询问子节点
        // intrinsic 宽度，而滚动视口不支持该查询；紧宽度在这层短路。
        content: body == null
            ? null
            : SizedBox(width: dialogWidth, child: _scrollable(body(ctx))),
        actions: actions?.call(ctx),
      ),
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
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _sheetTitle(ctx, title),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (body != null) body(ctx),
                      if (actions != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              for (final (i, action) in actions(
                                ctx,
                              ).indexed) ...[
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
            ],
          ),
        ),
      ),
    ),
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
}) async {
  final confirmed = await showAdaptiveModal<bool>(
    context: context,
    title: title,
    dialogWidth: dialogWidth,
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
Future<T?> showAdaptiveSelection<T>({
  required BuildContext context,
  required String title,
  required List<AdaptiveSelectionOption<T>> options,
  T? current,
  double dialogWidth = _defaultDialogWidth,
}) {
  return showAdaptiveModal<T>(
    context: context,
    title: title,
    dialogWidth: dialogWidth,
    body: (ctx) => RadioGroup<T>(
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
    ),
  );
}

/// 长内容弹层：tablet / desktop 用右侧面板（贴右、全高、宽默认 420），
/// mobile 仍用底部 sheet，tv 用居中对话框（预留）。
Future<T?> showAdaptivePanel<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder body,
  double width = _defaultPanelWidth,
}) {
  final tier = context.tier;
  if (_usesBottomSheet(tier)) {
    return showAdaptiveModal<T>(context: context, title: title, body: body);
  }
  if (tier == DeviceTier.tv) {
    // tv 预留：当前走居中对话框，后期补焦点管理。
    return showAdaptiveModal<T>(context: context, title: title, body: body);
  }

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
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            fontSize: 18,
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
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: _scrollable(body(ctx)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (ctx, animation, secondaryAnimation, child) {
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
