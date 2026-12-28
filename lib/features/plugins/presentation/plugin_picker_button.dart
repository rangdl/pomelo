import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../domain/plugin_record.dart';
import 'plugin_providers.dart';

/// 标题栏左侧的音源切换入口。
///
/// 全应用单选统一走 [showSelectionSheet];按插件 **id** 匹配,
/// 避免两个插件 platform 同名时选错。装了多个插件时首项提供
/// 「全部音源」，供搜索页做跨音源聚合搜索。
class PluginPickerButton extends ConsumerWidget {
  const PluginPickerButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugins = ref.watch(searchablePluginsProvider);
    if (plugins.isEmpty) return const SizedBox.shrink();
    final selectedId = ref.watch(selectedSearchPluginProvider);
    final allSelected =
        isAllSearchSourcesSelected(selectedId) && plugins.length > 1;
    final current = allSelected
        ? null
        : plugins.firstWhere(
            (p) => p.id == selectedId,
            orElse: () => plugins.first,
          );
    final scheme = Theme.of(context).colorScheme;
    // 按钮的 textStyle 会整体替换主题样式，必须显式带上主题字体，
    // 否则中文回退到系统字体，和界面其它文字字形不一致。
    final labelStyle =
        (Theme.of(context).textTheme.labelLarge ?? const TextStyle()).copyWith(
          fontSize: AppText.rowTitle,
        );

    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: () => _pick(
          context,
          ref,
          plugins,
          allSelected ? kAllSearchSourcesId : current!.id,
        ),
        icon: Icon(
          allSelected ? Icons.all_inclusive_rounded : Icons.extension_rounded,
          size: 16,
        ),
        label: Text(
          allSelected ? '全部音源' : current!.displayName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        style: TextButton.styleFrom(
          foregroundColor: scheme.onSurface,
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          visualDensity: VisualDensity.compact,
          textStyle: labelStyle,
        ),
      ),
    );
  }

  Future<void> _pick(
    BuildContext context,
    WidgetRef ref,
    List<PluginRecord> plugins,
    String currentId,
  ) async {
    final picked = await showSelectionSheet<String>(
      context: context,
      title: '选择音源',
      current: currentId,
      options: [
        if (plugins.length > 1)
          const SelectionOption(
            value: kAllSearchSourcesId,
            label: '全部音源',
            icon: Icons.all_inclusive_rounded,
          ),
        for (final plugin in plugins)
          SelectionOption(
            value: plugin.id,
            label: plugin.displayName,
            icon: Icons.extension_rounded,
          ),
      ],
    );
    if (picked != null) {
      ref.read(selectedSearchPluginProvider.notifier).select(picked);
    }
  }
}
