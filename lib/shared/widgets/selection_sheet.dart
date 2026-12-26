import 'package:flutter/material.dart';

import '../responsive/app_responsive.dart';
import '../ui/tokens.dart';

/// 单选弹层的一个选项。
class SelectionOption<T> {
  const SelectionOption({required this.value, required this.label, this.icon});

  final T value;
  final String label;
  final IconData? icon;
}

/// 单选选择器(全应用单选场景的统一入口)。
///
/// 薄封装：实际形态与行为由框架 `showAdaptiveSelection` 决定——移动端
/// 底部 sheet、平板/桌面居中对话框（宽度走 `AppLayout.modalWidthDesktop`）。
///
/// 用法:
/// ```dart
/// final picked = await showSelectionSheet<ThemeModeOption>(
///   context: context,
///   title: '主题模式',
///   current: mode,
///   options: [...],
/// );
/// ```
Future<T?> showSelectionSheet<T>({
  required BuildContext context,
  required String title,
  required List<SelectionOption<T>> options,
  T? current,
  String? description,
  double? maxHeightFactor = AppLayout.mobileListSheetHeightFactor,
}) {
  return showAdaptiveSelection<T>(
    context: context,
    title: title,
    current: current,
    description: description,
    dialogWidth: AppLayout.modalWidthDesktop,
    maxHeightFactor: maxHeightFactor,
    options: [
      for (final option in options)
        AdaptiveSelectionOption<T>(
          value: option.value,
          label: option.label,
          icon: option.icon,
        ),
    ],
  );
}
