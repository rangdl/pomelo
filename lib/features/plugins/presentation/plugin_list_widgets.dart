/// 插件列表的展示组件。
///
/// 从 `plugin_manager_screen.dart` 拆出：卡片、出身筛选、排序提示都属于
/// 「怎么展示一个插件」，与页面的增删改查流程无关。
library;

import 'package:flutter/material.dart';

import '../../../shared/ui/tokens.dart';
import '../domain/plugin_record.dart';

/// 顶部说明条：强调拖动排序会改变插件优先级。
class ReorderHint extends StatelessWidget {
  const ReorderHint({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.page,
        AppSpacing.sm,
        AppSpacing.page,
        AppSpacing.xs,
      ),
      child: Row(
        children: [
          Icon(
            Icons.drag_indicator_rounded,
            size: 16,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              '拖动右侧手柄可调整顺序，越靠前优先级越高',
              style: TextStyle(
                fontSize: AppText.compact,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 单个插件卡片：信息 + 状态 + 操作 + 兜底/取链开关。
class PluginCard extends StatelessWidget {
  const PluginCard({
    super.key,
    required this.plugin,
    required this.index,
    required this.busy,
    required this.onToggleEnabled,
    required this.onToggleFallback,
    required this.onToggleResolve,
    required this.onCheckUpdate,
    required this.onOpenUpdateUrl,
    required this.onIgnoreUpdate,
    required this.onRemove,
    required this.onOpenDetail,
  });

  final PluginRecord plugin;
  final int index;
  final bool busy;
  final ValueChanged<bool> onToggleEnabled;
  final ValueChanged<bool> onToggleFallback;
  final ValueChanged<bool> onToggleResolve;
  final VoidCallback onCheckUpdate;
  final VoidCallback onOpenUpdateUrl;
  final VoidCallback onIgnoreUpdate;
  final VoidCallback onRemove;
  final VoidCallback onOpenDetail;

  /// 版本号文本：插件有时自带 `v` 前缀，避免显示成 `vv3.2.20`。
  static String _versionText(String version) =>
      version.startsWith('v') || version.startsWith('V')
      ? version
      : 'v$version';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final muted = scheme.onSurfaceVariant;
    final version = plugin.version.trim().isEmpty ? '?' : plugin.version.trim();
    final sources = plugin.sourceKeys.isEmpty
        ? '未知音源'
        : plugin.sourceKeys.join(' · ');
    final hasUrl = plugin.srcUrl != null && plugin.srcUrl!.trim().isNotEmpty;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // 点插件主体进入设置子页；开关与更多菜单各自拦截手势，互不影响。
              Expanded(
                child: InkWell(
                  borderRadius: AppRadius.badgeBorder,
                  onTap: onOpenDetail,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      // 图标本身就是排序手柄：长按拖动调整优先级，
                      // 省掉右侧单独一列手柄占用的横向空间。
                      ReorderableDragStartListener(
                        index: index,
                        child: Tooltip(
                          message: '拖动调整顺序',
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: AppIconBadge.background(scheme),
                              borderRadius: AppRadius.badgeBorder,
                            ),
                            child: Icon(
                              Icons.drag_indicator_rounded,
                              size: 20,
                              color: AppIconBadge.foreground(scheme),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // 名字独占首行：chip 全部下移，避免窄屏时把名称挤下去。
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    plugin.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: AppText.rowTitle,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                if (plugin.hasUpdate) ...[
                                  const SizedBox(width: AppSpacing.xs),
                                  Icon(
                                    Icons.new_releases_rounded,
                                    size: 14,
                                    color: scheme.primary,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 3),
                            Wrap(
                              spacing: AppSpacing.xs,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                OriginChip(origin: plugin.displayOrigin),
                                PluginMetaChip(_versionText(version)),
                                // Wrap 不支持 flex 子项，音源文字用宽松高度包一层。
                                Text(
                                  sources,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: AppText.rowSubtitle,
                                    color: muted,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              // 右侧三个操作统一放进 40 高的槽位并居中，避免高度不一致看着错位。
              Tooltip(
                message: plugin.enabled ? '停用' : '启用',
                child: SizedBox(
                  width: 44,
                  height: 40,
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: Switch(
                      value: plugin.enabled,
                      onChanged: busy ? null : onToggleEnabled,
                    ),
                  ),
                ),
              ),
              PopupMenuButton<String>(
                tooltip: '更多操作',
                position: PopupMenuPosition.under,
                enabled: !busy,
                padding: EdgeInsets.zero,
                child: const SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.more_vert_rounded, size: 20),
                ),
                onSelected: (value) {
                  if (value == 'check') {
                    onCheckUpdate();
                  } else if (value == 'open') {
                    onOpenUpdateUrl();
                  } else if (value == 'ignore') {
                    onIgnoreUpdate();
                  } else if (value == 'delete') {
                    onRemove();
                  }
                },
                itemBuilder: (context) => [
                  if (hasUrl)
                    const PopupMenuItem(value: 'check', child: Text('检查更新')),
                  if (hasUrl)
                    const PopupMenuItem(
                      value: 'open',
                      child: Text('在浏览器打开更新地址'),
                    ),
                  if (plugin.hasUpdate)
                    const PopupMenuItem(value: 'ignore', child: Text('忽略更新提示')),
                  if (hasUrl || plugin.hasUpdate) const PopupMenuDivider(),
                  const PopupMenuItem(value: 'delete', child: Text('删除插件')),
                ],
              ),
            ],
          ),
          if (plugin.hasUpdate)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Row(
                children: [
                  Icon(
                    Icons.new_releases_rounded,
                    size: 14,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      plugin.updateLog ?? '有新版本',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppText.compact,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (!plugin.enabled)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                '已停用，不会参与搜索与取链',
                style: TextStyle(fontSize: AppText.compact, color: muted),
              ),
            ),
        ],
      ),
    );
  }
}

/// 轻量信息胶囊（版本号等）。
class PluginMetaChip extends StatelessWidget {
  const PluginMetaChip(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: 1,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: AppRadius.badgeBorder,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: AppText.compact,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 按出身筛选的 chips 行。
class OriginFilterBar extends StatelessWidget {
  const OriginFilterBar({
    super.key,
    required this.selected,
    required this.counts,
    required this.onSelect,
  });

  final PluginOrigin? selected;
  final Map<PluginOrigin, int> counts;
  final ValueChanged<PluginOrigin?> onSelect;

  @override
  Widget build(BuildContext context) {
    final total = counts.values.fold<int>(0, (a, b) => a + b);
    Widget chip(String label, bool on, VoidCallback onTap) => Padding(
      padding: const EdgeInsets.only(right: AppSpacing.sm),
      child: ChoiceChip(
        label: Text(label),
        selected: on,
        onSelected: (_) => onTap(),
        visualDensity: VisualDensity.compact,
      ),
    );

    return SizedBox(
      height: 52,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.page,
          vertical: AppSpacing.sm,
        ),
        children: [
          chip('全部 ($total)', selected == null, () => onSelect(null)),
          for (final origin in PluginOrigin.values)
            chip(
              '${origin.label} (${counts[origin] ?? 0})',
              selected == origin,
              () => onSelect(origin),
            ),
        ],
      ),
    );
  }
}

/// 插件出身标签。
class OriginChip extends StatelessWidget {
  const OriginChip({super.key, required this.origin});

  final PluginOrigin origin;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (origin) {
      PluginOrigin.pm => scheme.primary,
      PluginOrigin.musicfree => scheme.tertiary,
      PluginOrigin.lx => scheme.secondary,
    };
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: 1,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: AppRadius.badgeBorder,
      ),
      child: Text(
        origin.label,
        style: TextStyle(fontSize: AppText.compact, color: color),
      ),
    );
  }
}
