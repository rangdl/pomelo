import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/settings/app_font.dart';
import '../../../shared/settings/desktop_lyric.dart';
import '../../../shared/settings/home_section_order.dart';
import '../../../shared/settings/theme_color.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';

/// 外观设置：主题模式 / 主题色 / 字体。
class AppearanceSettingsScreen extends ConsumerWidget {
  const AppearanceSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeOptionProvider);
    final themeColor = ref.watch(themeColorProvider);
    final font = ref.watch(appFontProvider);
    final homeOrder = ref.watch(homeSectionOrderProvider);
    final desktopLyric = ref.watch(desktopLyricSettingsProvider);
    final hasDesktopLyric = ref
        .watch(platformCapabilitiesProvider)
        .hasDesktopLyricWindow;
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('外观设置')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('外观'),
            GroupCard(
              children: [
                // 3 个选项 → 点击轮询。
                CycleSettingItem<ThemeModeOption>(
                  icon: Icons.dark_mode_rounded,
                  title: '主题模式',
                  values: ThemeModeOption.values,
                  current: themeMode,
                  labelOf: (v) => v.label,
                  onChanged: (v) =>
                      ref.read(themeModeOptionProvider.notifier).set(v),
                ),
                SettingsItem(
                  icon: Icons.palette_rounded,
                  title: '主题色',
                  subtitle: themeColor.label,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: themeColor.color,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Icon(
                        Icons.chevron_right_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  onTap: () => _pickThemeColor(context, ref, themeColor),
                ),
                SettingsItem(
                  icon: Icons.font_download_rounded,
                  title: '字体',
                  subtitle: font.label,
                  onTap: () => _pickFont(context, ref, font),
                ),
                SettingsItem(
                  icon: Icons.space_dashboard_rounded,
                  title: '底部导航',
                  subtitle: '尺寸、动画风格与实时预览',
                  onTap: () => context.push('/settings/navbar'),
                ),
              ],
            ),
            const SectionHeader('首页'),
            GroupCard(
              children: [
                // 2 个选项 → 点击轮询。
                CycleSettingItem<HomeSectionOrder>(
                  icon: Icons.view_agenda_rounded,
                  title: '首页区块顺序',
                  values: HomeSectionOrder.values,
                  current: homeOrder,
                  labelOf: (v) => v.label,
                  onChanged: (v) =>
                      ref.read(homeSectionOrderProvider.notifier).set(v),
                ),
              ],
            ),
            if (hasDesktopLyric) ...[
              const SizedBox(height: AppSpacing.xl),
              const SectionHeader('桌面歌词'),
              GroupCard(
                children: [
                  SettingsItem(
                    icon: Icons.lyrics_rounded,
                    title: '桌面歌词窗口',
                    subtitle: desktopLyric.enabled
                        ? '独立置顶窗口，拖动可移动，可锁定/穿透'
                        : '在 Windows 桌面显示独立歌词窗口',
                    showChevron: false,
                    trailing: Switch(
                      value: desktopLyric.enabled,
                      onChanged: (v) => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setEnabled(v),
                    ),
                    onTap: () => ref
                        .read(desktopLyricSettingsProvider.notifier)
                        .setEnabled(!desktopLyric.enabled),
                  ),
                  if (desktopLyric.enabled) ...[
                    CycleSettingItem<DesktopLyricFontSize>(
                      icon: Icons.format_size_rounded,
                      title: '字号',
                      values: DesktopLyricFontSize.values,
                      current: desktopLyric.fontSize,
                      labelOf: (v) => v.label,
                      onChanged: (v) => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setFontSize(v),
                    ),
                    CycleSettingItem<DesktopLyricColor>(
                      icon: Icons.palette_rounded,
                      title: '文字颜色',
                      values: DesktopLyricColor.values,
                      current: desktopLyric.textColor,
                      labelOf: (v) => v.label,
                      onChanged: (v) => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setTextColor(v),
                    ),
                    CycleSettingItem<DesktopLyricColor>(
                      icon: Icons.border_color_rounded,
                      title: '描边颜色',
                      values: DesktopLyricColor.values,
                      current: desktopLyric.strokeColor,
                      labelOf: (v) => v.label,
                      onChanged: (v) => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setStrokeColor(v),
                    ),
                    SettingsItem(
                      icon: Icons.lock_rounded,
                      title: '锁定位置',
                      subtitle: desktopLyric.locked ? '已锁定，拖动不生效' : '允许拖动窗口',
                      showChevron: false,
                      trailing: Switch(
                        value: desktopLyric.locked,
                        onChanged: (v) => ref
                            .read(desktopLyricSettingsProvider.notifier)
                            .setLocked(v),
                      ),
                      onTap: () => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setLocked(!desktopLyric.locked),
                    ),
                    SettingsItem(
                      icon: Icons.touch_app_rounded,
                      title: '鼠标穿透',
                      subtitle: desktopLyric.clickThrough
                          ? '已开启：点击落到下方窗口'
                          : '关闭：可拖动歌词窗口',
                      showChevron: false,
                      trailing: Switch(
                        value: desktopLyric.clickThrough,
                        onChanged: (v) => ref
                            .read(desktopLyricSettingsProvider.notifier)
                            .setClickThrough(v),
                      ),
                      onTap: () => ref
                          .read(desktopLyricSettingsProvider.notifier)
                          .setClickThrough(!desktopLyric.clickThrough),
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 主题色选择弹层:色板网格,选中项打勾。
  Future<void> _pickThemeColor(
    BuildContext context,
    WidgetRef ref,
    AppThemeColor current,
  ) async {
    final picked = await showAppModal<AppThemeColor>(
      context: context,
      title: '主题色',
      body: (ctx) => Wrap(
        spacing: AppSpacing.xl,
        runSpacing: AppSpacing.lg,
        alignment: WrapAlignment.center,
        children: [
          for (final option in AppThemeColor.values)
            _ColorSwatch(
              color: option,
              selected: option == current,
              onTap: () => Navigator.pop(ctx, option),
            ),
        ],
      ),
    );
    if (picked != null) {
      await ref.read(themeColorProvider.notifier).set(picked);
    }
  }

  /// 字体选择：系统默认 / 内置（与 loomy 同款）/ 自定义上传。
  Future<void> _pickFont(
    BuildContext context,
    WidgetRef ref,
    AppFontSelection current,
  ) async {
    final action = await showAppModal<String>(
      context: context,
      title: '字体',
      body: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                0,
                AppSpacing.lg,
                AppSpacing.sm,
              ),
              child: Text(
                '内置字体与 loomy 同款，中英文观感统一；也可以上传本地字体文件。',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            RadioGroup<AppFontKind>(
              groupValue: current.kind,
              onChanged: (kind) {
                if (kind != null) Navigator.pop(ctx, kind.id);
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final kind in AppFontKind.values)
                    RadioListTile<AppFontKind>(
                      value: kind,
                      title: Text(kind.label),
                      subtitle: switch (kind) {
                        AppFontKind.system => null,
                        AppFontKind.bundled => const Text(bundledFontLabel),
                        AppFontKind.custom =>
                          current.customName == null
                              ? const Text('未上传，请从下方导入')
                              : Text(current.customName!),
                      },
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.upload_file_rounded),
              title: const Text('从文件导入字体'),
              subtitle: const Text('支持 .ttf / .otf / .ttc'),
              onTap: () => Navigator.pop(ctx, 'import'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;

    if (action == 'import') {
      await _importFont(context, ref);
      return;
    }
    final notifier = ref.read(appFontProvider.notifier);
    switch (action) {
      case 'system':
        await notifier.useSystem();
      case 'bundled':
        await notifier.useBundled();
      case 'custom':
        final ok = await notifier.useCustom();
        if (!ok && context.mounted) {
          _toast(context, '还没有可用的自定义字体，请先导入', isError: true);
        }
    }
  }

  /// 选择本地字体文件并立即应用。
  Future<void> _importFont(BuildContext context, WidgetRef ref) async {
    // iOS 的文件选择器只认 UTI，只给 extensions 会直接抛参数错误。
    const typeGroup = XTypeGroup(
      label: '字体文件',
      extensions: ['ttf', 'otf', 'ttc'],
      uniformTypeIdentifiers: ['public.font'],
      mimeTypes: ['font/ttf', 'font/otf', 'font/collection'],
    );
    XFile? file;
    try {
      file = await openFile(acceptedTypeGroups: const [typeGroup]);
    } catch (e) {
      if (context.mounted) _toast(context, '打开文件选择器失败: $e', isError: true);
      return;
    }
    if (file == null || !context.mounted) return;
    final ok = await ref
        .read(appFontProvider.notifier)
        .importFont(File(file.path), originalName: file.name);
    if (!context.mounted) return;
    _toast(
      context,
      ok ? '已应用字体：${file.name}' : '字体加载失败，请确认文件是有效的字体',
      isError: !ok,
      isSuccess: ok,
    );
  }

  void _toast(
    BuildContext context,
    String message, {
    bool isError = false,
    bool isSuccess = false,
  }) {
    if (isError) {
      TopToast.error(message);
    } else if (isSuccess) {
      TopToast.success(message);
    } else {
      TopToast.info(message);
    }
  }
}

/// 主题色色板圆:44 直径,选中时中心打勾。
class _ColorSwatch extends StatelessWidget {
  const _ColorSwatch({
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final AppThemeColor color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      mouseCursor: AppInteraction.clickCursor,
      onTap: onTap,
      customBorder: const CircleBorder(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: color.color,
              shape: BoxShape.circle,
            ),
            child: selected
                ? Icon(Icons.check_rounded, color: scheme.onPrimary)
                : null,
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            color.label,
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
