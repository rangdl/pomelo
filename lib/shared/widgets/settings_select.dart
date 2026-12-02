import 'package:flutter/material.dart';

import '../layout/window_class.dart';
import '../ui/tokens.dart';
import 'selection_sheet.dart';
import 'settings_item.dart';

/// 选项 >3 时的设置项入口。
///
/// 交互按窗口宽度分流：
/// - **移动端**：点击从底部弹出 sheet（单手可达）；
/// - **桌面端**：行尾直接是一个下拉菜单，点一下展开选项，
///   不必再弹对话框——桌面端弹底部 sheet / 模态框都很别扭。
///
/// 选项 ≤3 时不要用这个，改用 [CycleSettingItem]（点击即切换，更省步骤）。
class SettingsSelect<T> extends StatelessWidget {
  const SettingsSelect({
    super.key,
    required this.icon,
    required this.title,
    required this.options,
    required this.current,
    required this.onChanged,
    this.description,
  });

  final IconData icon;
  final String title;
  final List<SelectionOption<T>> options;
  final T current;
  final ValueChanged<T> onChanged;

  /// 弹层上的补充说明（仅移动端展示）。
  final String? description;

  @override
  Widget build(BuildContext context) {
    final compact = context.windowClass == WindowClass.compact;
    final scheme = Theme.of(context).colorScheme;
    final currentLabel = options
        .where((o) => o.value == current)
        .map((o) => o.label)
        .firstOrNull;

    if (compact) {
      return SettingsItem(
        icon: icon,
        title: title,
        subtitle: currentLabel,
        onTap: () async {
          final picked = await showSelectionSheet<T>(
            context: context,
            title: title,
            current: current,
            options: options,
            description: description,
          );
          if (picked != null) onChanged(picked);
        },
      );
    }

    // 桌面端：整行可点，右侧是内联下拉菜单。
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      leading: Container(
        width: AppIconBadge.size,
        height: AppIconBadge.size,
        decoration: BoxDecoration(
          color: AppIconBadge.background(scheme),
          borderRadius: AppRadius.badgeBorder,
        ),
        child: Icon(
          icon,
          size: AppIconBadge.glyphSize,
          color: AppIconBadge.foreground(scheme),
        ),
      ),
      title: Text(
        title,
        style: const TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: AppText.rowTitle,
        ),
      ),
      trailing: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: options.any((o) => o.value == current) ? current : null,
          borderRadius: BorderRadius.circular(AppRadius.card),
          isDense: true,
          items: [
            for (final option in options)
              DropdownMenuItem<T>(
                value: option.value,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (option.icon != null) ...[
                      Icon(option.icon, size: 16),
                      const SizedBox(width: AppSpacing.xs),
                    ],
                    Text(
                      option.label,
                      style: const TextStyle(fontSize: AppText.rowSubtitle),
                    ),
                  ],
                ),
              ),
          ],
          onChanged: (value) {
            if (value != null) onChanged(value);
          },
        ),
      ),
    );
  }
}
