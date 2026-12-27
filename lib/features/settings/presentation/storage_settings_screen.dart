import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/media/media_contract.dart';
import '../../../shared/settings/cache_limit.dart';
import '../../../shared/settings/offline_library.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../download/application/download_controller.dart';

/// 当前缓存占用（打开存储设置页时统计一次）。
final cacheUsageProvider = FutureProvider.autoDispose<MediaCacheUsage>((
  ref,
) async {
  final hooks = mediaRuntimeHooks;
  if (hooks == null) return MediaCacheUsage.empty;
  return hooks.readUsage();
});

/// 本地音乐库实际目录（自定义优先，否则平台默认目录）。
final localLibraryDirectoryProvider = FutureProvider.autoDispose<String>((
  ref,
) async {
  final custom = ref.watch(localLibraryPathProvider);
  final dir = await resolveLocalLibraryDirectory(customPath: custom);
  return dir.path;
});

/// 存储设置：缓存占用 / 上限 / 数据目录，以及各项缓存清理。
class StorageSettingsScreen extends ConsumerStatefulWidget {
  const StorageSettingsScreen({super.key});

  @override
  ConsumerState<StorageSettingsScreen> createState() =>
      _StorageSettingsScreenState();
}

class _StorageSettingsScreenState extends ConsumerState<StorageSettingsScreen> {
  /// 正在执行的清理动作(按行控制 loading,不整页闪)。
  final Set<String> _clearing = {};

  @override
  Widget build(BuildContext context) {
    final cacheLimit = ref.watch(cacheLimitProvider);
    final cacheUsage = ref.watch(cacheUsageProvider);
    final offlineEnabled = ref.watch(offlineLibraryEnabledProvider);
    final localLibraryDir = ref.watch(localLibraryDirectoryProvider);
    final downloadState = ref.watch(downloadControllerProvider);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('存储设置')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('存储'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.inventory_2_rounded,
                  title: '缓存占用',
                  subtitle: cacheUsage.when(
                    data: (usage) =>
                        '音频 ${_formatBytes(usage.audioBytes)} · '
                        '封面 ${_formatBytes(usage.coverBytes)}',
                    loading: () => '统计中…',
                    error: (_, _) => '统计失败',
                  ),
                ),
                SettingsSelect<CacheLimitOption>(
                  icon: Icons.data_usage_rounded,
                  title: '缓存上限',
                  current: cacheLimit,
                  options: [
                    for (final o in CacheLimitOption.values)
                      SelectionOption(value: o, label: o.label),
                  ],
                  onChanged: (v) async {
                    await ref.read(cacheLimitProvider.notifier).set(v);
                    ref.invalidate(cacheUsageProvider);
                  },
                ),
                SettingsItem(
                  icon: Icons.folder_open_rounded,
                  title: '数据目录',
                  subtitle: '查看配置与缓存所在位置',
                  onTap: _showDataDir,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('边听边存'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.save_alt_rounded,
                  title: '边听边存',
                  subtitle: offlineEnabled ? '开启：缓存完整后自动存入本地音乐库' : '关闭',
                  showChevron: false,
                  trailing: Switch(
                    value: offlineEnabled,
                    onChanged: (v) => _setOfflineEnabled(v),
                  ),
                  onTap: () => _setOfflineEnabled(!offlineEnabled),
                ),
                SettingsItem(
                  icon: Icons.folder_rounded,
                  title: '存储位置',
                  subtitle: localLibraryDir.when(
                    data: (path) => path,
                    loading: () => '读取中…',
                    error: (_, _) => '读取失败',
                  ),
                  onTap: _showLocalLibraryDir,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('离线下载'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.download_for_offline_rounded,
                  title: '下载管理',
                  subtitle: _downloadSummary(downloadState),
                  onTap: () => context.push('/downloads'),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('清理缓存'),
            GroupCard(
              children: [
                _clearItem(
                  key: 'audio',
                  icon: Icons.audio_file_rounded,
                  title: '清除音频缓存',
                  subtitle: '删除边播边存的歌曲文件',
                  label: '音频缓存',
                  action: () async {
                    await mediaRuntimeHooks?.clearAudioCache();
                  },
                ),
                _clearItem(
                  key: 'cover',
                  icon: Icons.image_rounded,
                  title: '清除封面缓存',
                  subtitle: '下次展示时重新下载',
                  label: '封面缓存',
                  action: () async {
                    await mediaRuntimeHooks?.clearCoverCache();
                  },
                ),
                _clearItem(
                  key: 'links',
                  icon: Icons.link_off_rounded,
                  title: '清除播放链接缓存',
                  subtitle: '下次播放时重新向音源取链',
                  label: '播放链接缓存',
                  action: () async {
                    await mediaRuntimeHooks?.clearLinkCache();
                  },
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Text(
                '清理后无法恢复，下次使用时会重新下载或向音源取链。',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 清理行:破坏性操作不带箭头(不跳转),执行中显示行级转圈。
  Widget _clearItem({
    required String key,
    required IconData icon,
    required String title,
    required String subtitle,
    required String label,
    required Future<void> Function() action,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final busy = _clearing.contains(key);
    return SettingsItem(
      icon: icon,
      title: title,
      subtitle: subtitle,
      danger: true,
      showChevron: false,
      trailing: busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(Icons.delete_outline_rounded, color: scheme.error),
      onTap: busy ? null : () => _clearCache(key, label, action),
    );
  }

  Future<void> _setOfflineEnabled(bool value) async {
    await ref.read(offlineLibraryEnabledProvider.notifier).set(value);
    if (!mounted) return;
    if (value) {
      TopToast.success('已开启边听边存，完整缓存会自动存入本地音乐库');
    }
  }

  Future<void> _showLocalLibraryDir() async {
    final custom = ref.read(localLibraryPathProvider);
    final dir = await resolveLocalLibraryDirectory(customPath: custom);
    if (!mounted) return;
    // iOS 没有系统目录选择器（file_selector 未实现 getDirectoryPath），
    // 且默认 Documents 已可在「文件」App 中访问，不提供自定义入口。
    final canPick = ref.read(platformCapabilitiesProvider).hasDirectoryPicker;
    await showAppModal<void>(
      context: context,
      title: '本地音乐库位置',
      body: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(dir.path),
          const SizedBox(height: AppSpacing.md),
          Text(
            custom == null ? '当前使用默认位置' : '当前使用自定义位置',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: (ctx) => [
        if (canPick)
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              await _pickLocalLibraryDir();
            },
            child: const Text('更改位置'),
          ),
        if (custom != null)
          TextButton(
            onPressed: () async {
              await ref.read(localLibraryPathProvider.notifier).set(null);
              ref.invalidate(localLibraryDirectoryProvider);
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('恢复默认'),
          ),
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: dir.path));
            if (ctx.mounted) Navigator.pop(ctx);
          },
          child: const Text('复制路径'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Future<void> _pickLocalLibraryDir() async {
    final current = await resolveLocalLibraryDirectory(
      customPath: ref.read(localLibraryPathProvider),
    );
    final picked = await getDirectoryPath(
      initialDirectory: current.path,
      confirmButtonText: '选择此目录',
    );
    if (picked == null || picked.trim().isEmpty) return;
    await ref.read(localLibraryPathProvider.notifier).set(picked);
    ref.invalidate(localLibraryDirectoryProvider);
    if (mounted) TopToast.success('已更新本地音乐库位置');
  }

  Future<void> _showDataDir() async {
    final dir = await getApplicationSupportDirectory();
    if (!mounted) return;
    await showAppModal<void>(
      context: context,
      title: '数据目录',
      body: (ctx) => SelectableText(dir.path),
      actions: (ctx) => [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: dir.path));
            if (ctx.mounted) Navigator.pop(ctx);
          },
          child: const Text('复制路径'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  /// 清理缓存:先二次确认,再按行统计 loading。
  Future<void> _clearCache(
    String key,
    String label,
    Future<void> Function() action,
  ) async {
    if (_clearing.contains(key)) return;
    final confirmed = await showAppConfirm(
      context: context,
      title: '清除$label',
      message: '清除后无法恢复，下次使用时会重新下载或向音源取链。',
      confirmLabel: '清除',
      danger: true,
    );
    if (!confirmed || !mounted) return;

    setState(() => _clearing.add(key));
    try {
      await action();
      ref.invalidate(cacheUsageProvider);
      if (mounted) {
        TopToast.success('已清除$label');
      }
    } catch (e) {
      // 清理是破坏性操作：失败要明确告知，而不是静默失败。
      if (mounted) {
        TopToast.error('清除$label 失败: $e');
      }
    } finally {
      if (mounted) setState(() => _clearing.remove(key));
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final text = unit == 0
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(value >= 100 ? 0 : 1);
    return '$text ${units[unit]}';
  }

  static String _downloadSummary(DownloadState state) {
    final downloaded = state.downloaded.length;
    final active = state.activeCount;
    if (active > 0) return '进行中 $active 首 · 已下载 $downloaded 首';
    return '已下载 $downloaded 首 · 队列与删除管理';
  }
}
