import 'package:flutter/material.dart';

import '../responsive/app_responsive.dart';
import 'adaptive_dialog.dart';

/// 统一右键 / 长按菜单项。
///
/// [T] 是菜单项的返回值类型；只关心「点了哪项」时可省略为 `void`。
class AppMenuItem<T> {
  const AppMenuItem({
    required this.label,
    this.icon,
    this.onTap,
    this.danger = false,
    this.value,
  });

  final String label;
  final IconData? icon;

  /// 选中后执行的回调；异步回调直接传 `async () { ... }`。
  final VoidCallback? onTap;

  /// 危险操作（删除/移除等）：文字与图标走 error 色。
  final bool danger;

  /// 选中时返回给调用方的值。
  final T? value;
}

/// 全应用统一的右键菜单入口（规范 §5.1）。
///
/// - 桌面 / 平板（非 compact）：在 [position]（全局坐标，通常来自
///   `onSecondaryTapDown` 的 `globalPosition`）处弹出 `showMenu`；
///   [position] 为空时定位到 [anchorContext] 下方（长按入口）；
/// - 移动端（compact）：以底部弹层列出同一组菜单项，与长按菜单复用。
///
/// 返回被选中项的 [AppMenuItem.value]；选中后执行其 [AppMenuItem.onTap]。
Future<T?> showAppContextMenu<T>({
  required BuildContext context,
  required List<AppMenuItem<T>> items,
  Offset? position,
  BuildContext? anchorContext,
  String? title,
}) async {
  if (items.isEmpty) return null;
  final compact = context.tier == DeviceTier.mobile;

  AppMenuItem<T>? selected;

  if (compact) {
    selected = await showAppModal<AppMenuItem<T>>(
      context: context,
      title: title ?? '操作',
      body: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in items)
                ListTile(
                  leading: item.icon == null
                      ? null
                      : Icon(
                          item.icon,
                          color: item.danger ? scheme.error : null,
                        ),
                  title: Text(
                    item.label,
                    style: item.danger ? TextStyle(color: scheme.error) : null,
                  ),
                  onTap: () => Navigator.pop(ctx, item),
                ),
            ],
          ),
        );
      },
    );
  } else {
    final overlay = Overlay.of(context, rootOverlay: true);
    final overlayBox = overlay.context.findRenderObject() as RenderBox?;
    final overlaySize = overlayBox?.size ?? Size.zero;
    selected = await showMenu<AppMenuItem<T>>(
      context: context,
      position: _menuRect(
        position: position,
        anchorContext: anchorContext,
        overlayBox: overlayBox,
        overlaySize: overlaySize,
      ),
      useRootNavigator: true,
      items: [
        for (final item in items)
          PopupMenuItem<AppMenuItem<T>>(
            value: item,
            child: _ContextMenuRow(item: item),
          ),
      ],
    );
  }

  if (selected == null) return null;
  selected.onTap?.call();
  return selected.value;
}

RelativeRect _menuRect({
  required Offset? position,
  required BuildContext? anchorContext,
  required RenderBox? overlayBox,
  required Size overlaySize,
}) {
  final full = Offset.zero & overlaySize;
  if (position != null && overlayBox != null) {
    final local = overlayBox.globalToLocal(position);
    return RelativeRect.fromRect(Rect.fromLTWH(local.dx, local.dy, 1, 1), full);
  }
  if (anchorContext != null && overlayBox != null) {
    final anchorBox = anchorContext.findRenderObject() as RenderBox?;
    if (anchorBox != null && anchorBox.hasSize) {
      final topLeft = anchorBox.localToGlobal(
        Offset.zero,
        ancestor: overlayBox,
      );
      return RelativeRect.fromRect(
        Rect.fromLTWH(topLeft.dx, topLeft.dy + anchorBox.size.height, 1, 1),
        full,
      );
    }
  }
  return RelativeRect.fromRect(
    Rect.fromLTWH(overlaySize.width / 2, overlaySize.height / 2, 1, 1),
    full,
  );
}

class _ContextMenuRow extends StatelessWidget {
  const _ContextMenuRow({required this.item});

  final AppMenuItem<Object?> item;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = item.danger ? scheme.error : null;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (item.icon != null) ...[
          Icon(item.icon, size: 18, color: color),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Text(item.label, style: TextStyle(color: color)),
        ),
      ],
    );
  }
}
