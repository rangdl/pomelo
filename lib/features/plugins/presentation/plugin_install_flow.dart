import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../application/plugin_content_service.dart';
import '../data/plugin_repository.dart';
import '../domain/plugin_definition.dart';
import '../domain/plugin_record.dart';
import '../runtime/pomelo_plugin_runtime.dart';
import 'library_providers.dart';
import 'plugin_checker.dart';
import 'plugin_providers.dart';

/// 插件安装流程：从文件 / 网络 / 分享链接导入，探测声明、预览、落库。
///
/// 从 `plugin_manager_screen.dart` 拆出：安装是一整条独立流程，有自己
/// 的输入框、弹层与错误处理，与「列表怎么展示」无关。页面只负责触发，
/// 并通过 [onBusy] 把「正在安装」的进度反映到标题栏。
class PluginInstallFlow {
  PluginInstallFlow({
    required this.ref,
    required this.context,
    required this.onBusy,
  });

  final WidgetRef ref;
  final BuildContext context;

  /// 安装/导入期间置为 true，页面据此显示进度条并禁用添加入口。
  final void Function(bool busy) onBusy;

  /// 网络导入弹层里的输入框控制器。
  ///
  /// 由调用方（页面 State）持有并统一释放：弹层关闭动画期间 TextField 仍会
  /// 重建，在 showAppModal 返回后立刻 dispose 会抛
  /// "A TextEditingController was used after being disposed"。
  final TextEditingController urlController = TextEditingController();

  /// 「导入分享链接」弹层里的输入框控制器（同样由页面 State 持有）。
  final TextEditingController importController = TextEditingController();

  void dispose() {
    urlController.dispose();
    importController.dispose();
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

  /// 从本地文件安装插件脚本（.js / .txt）。
  ///
  /// iOS 的文件选择器只认 UTI：只给 extensions 时会抛
  /// "should either allow all files, or have a non-empty uniformTypeIdentifiers"。
  /// 所以三个平台分别给对应字段——同时给也不会冲突，各平台只取自己要的。
  Future<void> installFromFile() async {
    const typeGroup = XTypeGroup(
      label: '插件脚本',
      extensions: ['js', 'txt'],
      // public.plain-text 覆盖 .txt 与无扩展名的纯文本脚本；
      // public.source-code 覆盖 .js 等源码文件。
      uniformTypeIdentifiers: ['public.plain-text', 'public.source-code'],
      mimeTypes: ['text/plain', 'application/javascript'],
    );
    XFile? file;
    try {
      file = await openFile(acceptedTypeGroups: const [typeGroup]);
    } catch (e) {
      _toast('打开文件选择器失败: $e', isError: true);
      return;
    }
    if (file == null) return;

    final String source;
    try {
      source = await file.readAsString();
    } catch (e) {
      _toast('读取文件失败: $e', isError: true);
      return;
    }
    final base = file.name.replaceAll(
      RegExp(r'\.(js|txt)$', caseSensitive: false),
      '',
    );
    await _installSource(source, fallbackName: base);
  }

  /// 从网络地址导入插件脚本。
  Future<void> installFromUrl() async {
    final controller = urlController..clear();
    final url = await showAppModal<String>(
      context: context,
      title: '从网络导入',
      body: (ctx) => TextField(
        controller: controller,
        autofocus: true,
        decoration: const InputDecoration(
          hintText: 'https://example.com/plugin.js',
          helperText: '支持自有格式插件与 LX 音源脚本直链',
        ),
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, controller.text),
          child: const Text('导入'),
        ),
      ],
    );
    // controller 由页面 State 持有，这里不释放（见 urlController）。
    if (url == null || url.trim().isEmpty) return;

    await _run(() async {
      final repo = await ref.read(pluginRepositoryProvider.future);
      final source = await repo.downloadForInstall(url.trim());
      final path = Uri.parse(url.trim()).pathSegments;
      final r = await _installWithPreview(
        repo,
        source,
        fallbackName: path.isEmpty
            ? 'plugin'
            : path.last.replaceAll(
                RegExp(r'\.(js|txt)$', caseSensitive: false),
                '',
              ),
      );
      if (r != null) _toast('已安装${_typeOf(r)}: ${r.name}', isSuccess: true);
    });
  }

  /// 导入插件分享链接（歌单/单曲）。
  ///
  /// 输入框下方展示各插件声明的 `hints`（官方在导入面板做同样的事）：
  /// 咪咕的版权说明、汽水的复制方式等，属于"导入前必须知道"的信息。
  Future<void> importShared() async {
    final controller = importController..clear();
    final importable = (ref.read(pluginListProvider).value ?? const [])
        .where(
          (p) =>
              p.enabled &&
              (p.supportedMethods.contains('importMusicSheet') ||
                  p.supportedMethods.contains('importMusicItem')),
        )
        .toList();
    final hintLines = <(String, String)>[
      for (final p in importable)
        for (final key in const ['importMusicSheet', 'importMusicItem'])
          for (final text in p.hints[key] ?? const <String>[])
            if (text.trim().isNotEmpty) (p.displayName, text.trim()),
    ];
    final url = await showAppModal<String>(
      context: context,
      title: '导入分享链接',
      body: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: controller,
              decoration: const InputDecoration(hintText: '粘贴插件分享的歌单/单曲链接或口令'),
            ),
            if (hintLines.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.md),
              for (final (platform, text) in hintLines)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                  child: Text(
                    '· $platform：$text',
                    style: TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, controller.text),
          child: const Text('导入'),
        ),
      ],
    );
    // controller 由页面 State 持有，此处不释放（见 importController）。
    if (url == null || url.trim().isEmpty) return;

    onBusy(true);
    List<Track> tracks;
    try {
      tracks = await ref
          .read(pluginContentServiceProvider)
          .importShared(url.trim());
    } catch (e) {
      onBusy(false);
      _toast('导入失败: $e', isError: true);
      return;
    }
    onBusy(false);

    if (tracks.isEmpty) {
      _toast('没有插件能导入该链接', isError: true);
      return;
    }
    await _showImportedTracks(tracks);
  }

  Future<void> _showImportedTracks(List<Track> tracks) {
    // 高度用上限语义（[HeightCap]）：导入少量歌曲时按内容收缩，长列表才封顶到
    // AppLayout.mobileListSheetHeightFactor 并在列表内滚动，不再写死 420。
    return showAppModal<void>(
      context: context,
      title: '已导入 ${tracks.length} 首',
      body: (_) => HeightCap(
        factor: AppLayout.mobileListSheetHeightFactor,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: () async {
                    final added = await ref
                        .read(favoritesProvider.notifier)
                        .addAll(tracks);
                    TopToast.success(added > 0 ? '已收藏 $added 首' : '这些歌曲已在收藏中');
                  },
                  icon: const Icon(Icons.favorite_rounded, size: 18),
                  label: const Text('全部收藏'),
                ),
              ],
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: tracks.length,
                itemBuilder: (ctx, index) => TrackTile(
                  item: tracks[index],
                  onTap: () {
                    ref.read(playerActionsProvider).playFromList(tracks, index);
                    Navigator.pop(ctx);
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 安装一段脚本源码（文件与网络导入共用）。
  Future<void> _installSource(String source, {String? fallbackName}) async {
    if (source.trim().isEmpty) {
      _toast('脚本内容为空', isError: true);
      return;
    }
    await _run(() async {
      final repo = await ref.read(pluginRepositoryProvider.future);
      final r = await _installWithPreview(
        repo,
        source,
        fallbackName: fallbackName,
      );
      if (r != null) _toast('已安装${_typeOf(r)}: ${r.name}', isSuccess: true);
    });
  }

  /// 先探测声明并展示安装预览，确认后再落库。
  Future<PluginRecord?> _installWithPreview(
    PluginRepository repo,
    String source, {
    String? fallbackName,
  }) async {
    final loaded = await repo.probe(source, name: fallbackName ?? 'plugin');
    if (loaded.isPm) {
      // 声明不合法时在预览前就报错。
      PomeloDefinition.from(
        loaded,
        hostVersion: PomeloPluginRuntime.hostVersion,
      );
    }
    final confirmed = await _showInstallPreview(loaded);
    if (confirmed != true) return null;
    final record = await repo.install(source, fallbackName: fallbackName);
    ref.invalidate(pluginRuntimeProvider(record.id));
    return record;
  }

  Future<bool?> _showInstallPreview(PluginLoadResult loaded) {
    final sources = loaded.isPm
        ? loaded.sources.map((s) => s.name).join(' · ')
        : loaded.sourceKeys.join(' · ');
    final format = loaded.isPm
        ? 'PM'
        : (loaded.isLxCompat ? 'LX' : 'MusicFree');
    // 能力按分组展示（搜索 / 取链播放 / 歌词……），权限单独一行列出索要的资源。
    final capabilities = loaded.capabilities.map(capabilityLabel).toList();
    final permissions = loaded.permissions.map(permissionLabel).toList();
    final lines = <(String, String)>[
      ('格式', format),
      ('名称', loaded.platform),
      ('版本', loaded.version.isEmpty ? '未知' : loaded.version),
      ('作者', loaded.author.isEmpty ? '未知' : loaded.author),
      ('能力', capabilities.isEmpty ? '未声明' : capabilities.join(' · ')),
      (
        '权限',
        permissions.isEmpty
            ? (loaded.isPm ? '未申请' : '未声明（第三方格式）')
            : permissions.join(' · '),
      ),
      ('音源', sources.isEmpty ? '无' : sources),
    ];
    return showAppModal<bool>(
      context: context,
      title: '确认安装',
      body: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (label, value) in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 56,
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: AppText.rowSubtitle,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Expanded(child: Text(value)),
                ],
              ),
            ),
          if (loaded.warning != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              loaded.warning!,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: Theme.of(ctx).colorScheme.error,
              ),
            ),
          ],
        ],
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('安装'),
        ),
      ],
    );
  }

  Future<void> _run(Future<void> Function() action) async {
    onBusy(true);
    try {
      await action();
      ref.invalidate(pluginListProvider);
    } catch (e) {
      _toast('$e', isError: true);
    } finally {
      onBusy(false);
    }
  }

  String _typeOf(PluginRecord r) => r.isPm
      ? ' PM 插件'
      : (r.canProvideMediaSource && r.supportedMethods.length == 1
            ? '音源脚本'
            : '插件');
}
