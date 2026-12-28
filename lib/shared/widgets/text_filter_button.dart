import 'package:flutter/material.dart';

import '../ui/tokens.dart';

/// 纯文字横排筛选项（规范 §8：筛选/标签统一纯文字横排，禁止 ChoiceChip）。
///
/// 选中态 `primary` + `w600`，未选中 `onSurfaceVariant`；无边框无容器，
/// 最小热区 40（`ConstrainedBox(minHeight: 40)`）。
class TextFilterButton extends StatelessWidget {
  const TextFilterButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: InkWell(
          mouseCursor: AppInteraction.clickCursor,
          borderRadius: BorderRadius.circular(AppRadius.badge),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: AppText.rowTitle,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? scheme.primary : scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
