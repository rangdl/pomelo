import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../application/settings_reset_service.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';

/// 设置页:分组卡片列表(iOS 设置风格)。
///
/// 一级页只保留入口，具体设置项拆到二级页（外观 / 播放 / 存储），
/// 避免设置项越加越长、需要长时间滚动。
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 底部留白统一由 pageBottomPadding 计算：跟随导航胶囊高度、计入安全区，
    // 并且只在实际显示浮层时才留空间。
    final bottomInset = pageBottomPadding(context, ref, hasNavigation: true);
    return ContentFrame(
      child: ListView(
        // 固定 PageStorageKey：底部留白随导航胶囊高度变化时会重建列表，
        // 没有 key 的话滚动位置会被丢掉（表现为「滑到底又跳回去」）。
        key: const PageStorageKey<String>('settings-home'),
        padding: EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.sm,
          AppSpacing.page,
          bottomInset,
        ),
        children: [
          const SectionHeader('偏好设置'),
          GroupCard(
            children: [
              SettingsItem(
                icon: Icons.palette_rounded,
                title: '外观设置',
                subtitle: '主题模式、主题色与字体',
                onTap: () => context.push('/settings/appearance'),
              ),
              SettingsItem(
                icon: Icons.play_circle_outline_rounded,
                title: '播放设置',
                subtitle: '音质、音量、播放速度与定时器',
                onTap: () => context.push('/settings/playback'),
              ),
              SettingsItem(
                icon: Icons.insights_rounded,
                title: '听歌统计',
                subtitle: '累计时长、最近 7 天与最常听',
                onTap: () => context.push('/settings/stats'),
              ),
              SettingsItem(
                icon: Icons.cast_rounded,
                title: 'DLNA 设备',
                subtitle: '发现局域网内的音箱、电视等投送设备',
                onTap: () => context.push('/settings/dlna'),
              ),
              SettingsItem(
                icon: Icons.settings_backup_restore_rounded,
                title: '还原默认设置',
                subtitle: '只重置外观与播放偏好，不动账号与备份配置',
                onTap: () => _confirmReset(context, ref),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xl),
          const SectionHeader('插件设置'),
          GroupCard(
            children: [
              SettingsItem(
                icon: Icons.extension_rounded,
                title: '插件管理',
                subtitle: '安装、启停与更新插件（音源脚本自动兼容）',
                onTap: () => context.push('/plugins'),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xl),
          const SectionHeader('存储设置'),
          GroupCard(
            children: [
              SettingsItem(
                icon: Icons.folder_rounded,
                title: '存储管理',
                subtitle: '缓存占用、上限、数据目录与清理',
                onTap: () => context.push('/settings/storage'),
              ),
              SettingsItem(
                icon: Icons.dns_rounded,
                title: '文件源',
                subtitle: '本地目录、SMB、WebDAV、NFS 与 SFTP',
                onTap: () => context.push('/settings/file-sources'),
              ),
              SettingsItem(
                icon: Icons.backup_rounded,
                title: 'WebDAV 备份',
                subtitle: '把设置、收藏、插件等数据备份到网盘',
                onTap: () => context.push('/settings/backup'),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xl),
          const SectionHeader('关于'),
          GroupCard(
            children: [
              const SettingsItem(
                icon: Icons.info_outline_rounded,
                title: '柚子音乐',
                subtitle: '本地优先的 Flutter 音乐播放器',
              ),
              SettingsItem(
                icon: Icons.article_rounded,
                title: '运行日志',
                subtitle: '查看最近的错误与运行记录',
                onTap: () => context.push('/logs'),
              ),
              SettingsItem(
                icon: Icons.description_outlined,
                title: '开源许可',
                subtitle: '查看第三方库许可',
                onTap: () => context.push('/licenses'),
              ),
            ],
          ),
          const _VersionFooter(),
        ],
      ),
    );
  }

  /// 一键还原：二次确认后重置**界面偏好类**设置。
  ///
  /// 用 `danger: true` 的强确认：这个动作会让用户的主题、字体、音质、
  /// 均衡器等偏好全部回到默认，误触代价不小。
  /// 文案里明确写出「不动账号与备份」——用户最担心的是还原把它填过的
  /// WebDAV 地址与插件登录清掉，而那恰好是白名单保护的部分。
  Future<void> _confirmReset(BuildContext context, WidgetRef ref) async {
    final ok = await showAppConfirm(
      context: context,
      title: '还原默认设置？',
      message:
          '将把外观、播放、均衡器、导航栏等偏好恢复为默认值。\n\n'
          '插件登录、WebDAV 备份配置、收藏与播放历史**不会**被清除。',
      confirmLabel: '还原',
      danger: true,
    );
    if (!ok || !context.mounted) return;
    await ref.read(settingsResetServiceProvider).resetToDefaults();
    if (!context.mounted) return;
    TopToast.success('已还原默认设置');
  }
}

/// 页面最底部的版本号。
class _VersionFooter extends StatelessWidget {
  const _VersionFooter();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<PackageInfo>(
      future: PackageInfo.fromPlatform(),
      builder: (context, snap) {
        final info = snap.data;
        if (info == null) return const SizedBox(height: AppSpacing.xl);
        // 只显示「版本号（构建号）」，与安装包一致。
        final version = info.buildNumber.isEmpty
            ? info.version
            : '${info.version} (${info.buildNumber})';
        return Padding(
          padding: const EdgeInsets.only(top: AppSpacing.lg),
          child: Center(
            child: Text(
              '柚子音乐 $version',
              style: TextStyle(
                fontSize: AppText.compact,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        );
      },
    );
  }
}
