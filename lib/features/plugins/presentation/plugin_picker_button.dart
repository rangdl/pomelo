import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../domain/plugin_record.dart';
import 'plugin_providers.dart';

/// 标题栏左侧的插件切换入口。
///
/// 全应用单选统一走 [showSelectionSheet];按插件 **id** 匹配,
/// 避免两个插件 platform 同名时选错。
class PluginPickerButton extends ConsumerWidget {
  const PluginPickerButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugins = ref.watch(searchablePluginsProvider);
    if (plugins.isEmpty) return const SizedBox.shrink();
    final selectedId = ref.watch(selectedSearchPluginProvider);
    final current = plugins.firstWhere(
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
        onPressed: () => _pick(context, ref, plugins, current),
        icon: const Icon(Icons.extension_rounded, size: 16),
        label: Text(
          current.displayName,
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
    PluginRecord current,
  ) async {
    final picked = await showSelectionSheet<String>(
      context: context,
      title: '选择插件',
      current: current.id,
      options: [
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
