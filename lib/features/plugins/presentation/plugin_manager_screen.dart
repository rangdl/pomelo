import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/plugin_repository.dart';
import '../domain/plugin_record.dart';
import 'plugin_install_flow.dart';
import 'plugin_list_widgets.dart';
import 'plugin_providers.dart';

/// 插件管理页（从设置页进入的全屏二级页）。
///
/// 插件格式在导入时自动识别：自有格式插件与 LX 音源脚本统一管理，
/// 用户无需关心脚本出身。列表支持拖拽手动排序，顺序即播放/兜底时的优先级。
class PluginManagerScreen extends ConsumerStatefulWidget {
  const PluginManagerScreen({super.key});

  @override
  ConsumerState<PluginManagerScreen> createState() =>
      _PluginManagerScreenState();
}

class _PluginManagerScreenState extends ConsumerState<PluginManagerScreen> {
  bool _busy = false;

  /// 安装流程：文件 / 网络 / 分享链接导入，以及安装预览。
  ///
  /// 输入框控制器由 [PluginInstallFlow] 持有，但它必须在页面 State 里创建：
  /// 弹层关闭动画期间 TextField 仍会重建，提前 dispose 会抛
  /// "A TextEditingController was used after being disposed"。
  late final PluginInstallFlow _install = PluginInstallFlow(
    ref: ref,
    context: context,
    onBusy: _setBusy,
  );

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busy = busy);
  }

  @override
  void dispose() {
    _install.dispose();
    super.dispose();
  }

  /// 出身筛选；null 表示全部。
  PluginOrigin? _originFilter;

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      ref.invalidate(pluginListProvider);
    } catch (e) {
      if (mounted) _toast('失败: $e', isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 轻量操作（开关/删除等）：不切全屏 loading，避免页面闪一下。
  Future<void> _runQuiet(Future<void> Function() action) async {
    try {
      await action();
      ref.invalidate(pluginListProvider);
    } catch (e) {
      if (mounted) _toast('失败: $e', isError: true);
    }
  }

  void _toast(String message, {bool isError = false, bool isSuccess = false}) {
    if (isError) {
      TopToast.error(message);
    } else if (isSuccess) {
      TopToast.success(message);
    } else {
      TopToast.info(message);
    }
  }

  /// 更新地址未必是 JS 直链（可能是发布页/仓库/主页），统一支持浏览器打开。
  Future<void> _openInBrowser(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      _toast('更新地址无效: $url', isError: true);
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok) _toast('无法打开浏览器', isError: true);
    } catch (e) {
      _toast('无法打开浏览器: $e', isError: true);
    }
  }

  Future<void> _checkUpdate(PluginRecord plugin, PluginRepository repo) async {
    setState(() => _busy = true);
    PluginUpdateResult? update;
    try {
      update = await repo.checkUpdate(plugin);
    } catch (e) {
      if (mounted) {
        _toast('检查更新失败: $e（可尝试"在浏览器打开更新地址"）', isError: true);
      }
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);

    if (update == null) {
      _toast('已是最新版本');
      return;
    }

    final srcUrl = plugin.srcUrl?.trim();
    final confirmed = await showAppModal<bool>(
      context: context,
      title: '发现新版本 ${update.version}',
      body: (ctx) => Text(update!.log ?? '是否更新 ${plugin.displayName}？'),
      actions: (ctx) => [
        // 更新地址未必是 JS 直链，也允许直接到浏览器里查看发布页。
        if (srcUrl != null && srcUrl.isNotEmpty)
          TextButton(
            onPressed: () {
              Navigator.pop(ctx, false);
              _openInBrowser(srcUrl);
            },
            child: const Text('浏览器打开'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('稍后'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('更新'),
        ),
      ],
    );
    if (confirmed != true) return;
    await _run(() async {
      final r = await repo.install(
        update!.source,
        fallbackName: plugin.platform,
      );
      ref.invalidate(pluginRuntimeProvider(r.id));
      if (mounted) _toast('已更新: ${plugin.displayName}', isSuccess: true);
    });
  }

  Future<void> _toggleEnabled(PluginRecord p, bool value) =>
      _runQuiet(() async {
        final repo = await ref.read(pluginRepositoryProvider.future);
        await repo.setEnabled(p.id, value);
      });

  Future<void> _toggleFallback(PluginRecord p, bool value) =>
      _runQuiet(() async {
        final repo = await ref.read(pluginRepositoryProvider.future);
        await repo.setAllowFallback(p.id, value);
      });

  Future<void> _toggleResolve(PluginRecord p, bool disabled) =>
      _runQuiet(() async {
        final repo = await ref.read(pluginRepositoryProvider.future);
        await repo.setDisableResolve(p.id, disabled);
      });

  /// 删除插件：先二次确认，避免误点导致脚本丢失。
  Future<void> _remove(PluginRecord p) async {
    final confirmed = await showAppConfirm(
      context: context,
      title: '删除插件',
      message: '确定删除「${p.displayName}」吗？删除后其配置与音源信息将一并移除。',
      confirmLabel: '删除',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    await _runQuiet(() async {
      final repo = await ref.read(pluginRepositoryProvider.future);
      await repo.remove(p.id);
      ref.invalidate(pluginRuntimeProvider(p.id));
    });
  }

  Future<void> _ignoreUpdate(PluginRecord p) async {
    final repo = await ref.read(pluginRepositoryProvider.future);
    await repo.clearUpdateLog(p.id);
    ref.invalidate(pluginListProvider);
  }

  Future<void> _checkUpdateById(PluginRecord p) async {
    final repo = await ref.read(pluginRepositoryProvider.future);
    await _checkUpdate(p, repo);
  }

  /// 拖拽排序：原地保存，不触发全屏 loading，避免拖动结束列表闪一下。
  Future<void> _reorder(int oldIndex, int newIndex) async {
    try {
      final repo = await ref.read(pluginRepositoryProvider.future);
      await repo.moveTo(oldIndex, newIndex);
      ref.invalidate(pluginListProvider);
    } catch (e) {
      if (mounted) _toast('排序失败: $e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final listAsync = ref.watch(pluginListProvider);
    final allPlugins = listAsync.value ?? const <PluginRecord>[];
    final list = _originFilter == null
        ? allPlugins
        : allPlugins.where((p) => p.displayOrigin == _originFilter).toList();
    final clearedLegacy =
        ref.watch(pluginRepositoryProvider).value?.clearedLegacy ?? false;
    final scheme = Theme.of(context).colorScheme;
    final cardColor = Theme.of(context).cardTheme.color ?? scheme.surface;

    return Scaffold(
      appBar: AppBar(
        title: const Text('插件管理'),
        actions: [
          IconButton(
            tooltip: '兜底链',
            icon: const Icon(Icons.account_tree_rounded),
            onPressed: () => context.push('/fallback-chain'),
          ),
          PopupMenuButton<String>(
            tooltip: '添加插件',
            position: PopupMenuPosition.under,
            enabled: !_busy,
            icon: const Icon(Icons.add_rounded),
            onSelected: (value) {
              switch (value) {
                case 'url':
                  _install.installFromUrl();
                case 'import':
                  _install.importShared();
                default:
                  _install.installFromFile();
              }
            },
            itemBuilder: (context) => const [
              PopupMenuItem(value: 'file', child: Text('从文件安装')),
              PopupMenuItem(value: 'url', child: Text('从网络导入')),
              PopupMenuDivider(),
              PopupMenuItem(value: 'import', child: Text('导入分享链接')),
            ],
          ),
          const SizedBox(width: AppSpacing.sm),
        ],
      ),
      // 安装/更新期间保留列表可见,只在标题栏下方显示进度,避免整页闪一下。
      body: listAsync.isLoading && allPlugins.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : allPlugins.isEmpty
          ? EmptyState(
              icon: Icons.extension_rounded,
              title: clearedLegacy ? '插件体系已升级' : '暂无插件',
              message: clearedLegacy
                  ? '新版统一了插件格式，旧的 MusicFree 插件与 LX 脚本记录已清空，请重新导入。'
                  : '安装插件后即可搜索、浏览榜单并解析播放链接。',
              actions: [
                FilledButton.icon(
                  onPressed: _install.installFromFile,
                  icon: const Icon(Icons.file_open_rounded),
                  label: const Text('从文件安装'),
                ),
                OutlinedButton.icon(
                  onPressed: _install.installFromUrl,
                  icon: const Icon(Icons.cloud_download_rounded),
                  label: const Text('从网络导入'),
                ),
              ],
            )
          : ContentFrame(
              child: Column(
                children: [
                  if (_busy) const LinearProgressIndicator(minHeight: 2),
                  OriginFilterBar(
                    selected: _originFilter,
                    counts: {
                      for (final o in PluginOrigin.values)
                        o: allPlugins.where((p) => p.displayOrigin == o).length,
                    },
                    onSelect: (o) => setState(() => _originFilter = o),
                  ),
                  if (list.isNotEmpty) const ReorderHint(),
                  if (list.isEmpty)
                    const Expanded(child: Center(child: Text('该分类下没有插件')))
                  // 整个可排序列表共用一张卡片,与设置页的分组卡语言一致。
                  else
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.page,
                          AppSpacing.xs,
                          AppSpacing.page,
                          0,
                        ),
                        child: Material(
                          color: cardColor,
                          borderRadius: AppRadius.cardBorder,
                          clipBehavior: Clip.antiAlias,
                          child: ReorderableListView.builder(
                            // 列表延伸到播放胶囊下方,底部留出胶囊高度,
                            // 保证最后一项也能滚动到胶囊上方。
                            padding: EdgeInsets.only(
                              bottom: pageBottomPadding(context, ref),
                            ),
                            buildDefaultDragHandles: false,
                            itemCount: list.length,
                            onReorderItem: _reorder,
                            proxyDecorator: (child, index, animation) =>
                                Material(
                                  color: scheme.surfaceContainerHigh,
                                  elevation: 0,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: AppRadius.cardBorder,
                                    side: BorderSide(
                                      color: scheme.primary,
                                      width: 1.5,
                                    ),
                                  ),
                                  clipBehavior: Clip.antiAlias,
                                  child: child,
                                ),
                            itemBuilder: (context, index) {
                              final p = list[index];
                              return Column(
                                key: ValueKey(p.id),
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  PluginCard(
                                    plugin: p,
                                    index: index,
                                    busy: _busy,
                                    onToggleEnabled: (v) =>
                                        _toggleEnabled(p, v),
                                    onToggleFallback: (v) =>
                                        _toggleFallback(p, v),
                                    onToggleResolve: (v) =>
                                        _toggleResolve(p, v),
                                    onCheckUpdate: () => _checkUpdateById(p),
                                    onOpenUpdateUrl: () =>
                                        _openInBrowser(p.srcUrl!.trim()),
                                    onIgnoreUpdate: () => _ignoreUpdate(p),
                                    onRemove: () => _remove(p),
                                    onOpenDetail: () => context.push(
                                      '/plugin-detail',
                                      extra: p.id,
                                    ),
                                  ),
                                  if (index != list.length - 1)
                                    Divider(
                                      height: 1,
                                      indent: AppSpacing.dividerIndentSettings,
                                      endIndent: AppSpacing.sm,
                                    ),
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
    );
  }
}
