import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/settings/tls_policy.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/collection_favorite_providers.dart';
import '../../library/presentation/playlist_providers.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../data/backup_config.dart';
import '../data/backup_secrets.dart';
import '../data/backup_service.dart';
import '../data/local_backup_service.dart';
import '../data/webdav_client.dart';
import '../domain/backup_manifest.dart';

/// WebDAV 密码是否已设置（打开页面时读一次）。
final _hasPasswordProvider = FutureProvider.autoDispose<bool>((ref) async {
  final pwd = await BackupSecrets().readPassword();
  return pwd != null && pwd.isNotEmpty;
});

/// WebDAV 备份设置页：配置服务器 + 选择范围 + 立即备份/恢复。
class BackupSettingsScreen extends ConsumerStatefulWidget {
  const BackupSettingsScreen({super.key});

  @override
  ConsumerState<BackupSettingsScreen> createState() =>
      _BackupSettingsScreenState();
}

class _BackupSettingsScreenState extends ConsumerState<BackupSettingsScreen> {
  bool _busy = false;
  String? _lastResult;

  /// 「WebDAV 连接」弹层里的三个输入框控制器。
  ///
  /// 由页面 State 持有并统一释放：弹层关闭动画期间 TextField 仍会重建，
  /// 在 showAppModal 返回后立刻 dispose 会抛
  /// "A TextEditingController was used after being disposed"（见
  /// docs/pitfalls.md 第 2 条）。
  final _urlCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  final _pwdCtrl = TextEditingController();

  @override
  void dispose() {
    _urlCtrl.dispose();
    _userCtrl.dispose();
    _pwdCtrl.dispose();
    super.dispose();
  }

  BackupService _service(BackupConfig config, String password) {
    final tls = ref.read(tlsPolicyProvider);
    return BackupService(
      config: config,
      password: password,
      allowInvalidCertificate: tls.allowInvalidCertificate,
      // 收藏 / 历史 / 插件 / 播放快照在 SQLite 里，备份需要它才能导出。
      database: ref.read(libraryDatabaseProvider),
    );
  }

  Future<String?> _readPasswordWithPrompt() async {
    var pwd = await BackupSecrets().readPassword();
    if (pwd == null || pwd.isEmpty) {
      if (mounted) TopToast.error('请先设置 WebDAV 密码');
      return null;
    }
    return pwd;
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(backupConfigProvider);
    final hasPassword = ref.watch(_hasPasswordProvider);
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('WebDAV 备份')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('服务器'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.cloud_outlined,
                  title: '服务器地址',
                  subtitle: config.baseUrl.isEmpty ? '未设置' : config.baseUrl,
                  onTap: _busy ? null : _editConnection,
                ),
                SettingsItem(
                  icon: Icons.person_outline_rounded,
                  title: '用户名',
                  subtitle: config.username.isEmpty ? '未设置' : config.username,
                  onTap: _busy ? null : _editConnection,
                ),
                SettingsItem(
                  icon: Icons.lock_outline_rounded,
                  title: '密码',
                  subtitle: hasPassword.when(
                    data: (set) => set ? '已设置' : '未设置',
                    loading: () => '读取中…',
                    error: (_, _) => '读取失败',
                  ),
                  onTap: _busy ? null : _editConnection,
                ),
                SettingsItem(
                  icon: Icons.wifi_tethering_rounded,
                  title: '测试连接',
                  subtitle: '校验地址与账号密码是否正确',
                  showChevron: false,
                  trailing: _busy
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : null,
                  onTap: _busy ? null : _testConnection,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('备份范围'),
            GroupCard(
              children: [
                for (final section in BackupSection.values)
                  _sectionSwitch(
                    section,
                    config.effectiveSections.contains(section.key),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('安全'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.lock_outline_rounded,
                  title: '备份包含插件登录凭证',
                  subtitle:
                      '开启后，插件的登录令牌会随备份一起上传到远端。'
                      '请确认你的 WebDAV 服务器可信；关闭则恢复后需重新登录。',
                  showChevron: false,
                  trailing: Switch(
                    value: config.includeCredentials,
                    onChanged: _busy
                        ? null
                        : (v) => _toggleIncludeCredentials(v),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('操作'),
            GroupCard(
              children: [
                SettingsItem(
                  icon: Icons.backup_outlined,
                  title: '立即备份',
                  subtitle: '把所选数据上传到远端（覆盖旧备份）',
                  showChevron: false,
                  onTap: _busy ? null : _backup,
                ),
                SettingsItem(
                  icon: Icons.restore_rounded,
                  title: '从远端恢复',
                  subtitle: '下载最新备份并覆盖本地所选数据',
                  showChevron: false,
                  danger: true,
                  onTap: _busy ? null : _restore,
                ),
                SettingsItem(
                  icon: Icons.save_alt_rounded,
                  title: '导出到本地文件',
                  subtitle: '把所选数据保存为 zip 备份文件',
                  showChevron: false,
                  onTap: _busy ? null : _exportLocal,
                ),
                SettingsItem(
                  icon: Icons.folder_open_rounded,
                  title: '从本地文件恢复',
                  subtitle: '选择本地 zip 备份文件并覆盖本地所选数据',
                  showChevron: false,
                  danger: true,
                  onTap: _busy ? null : _restoreLocal,
                ),
              ],
            ),
            if (_lastResult != null) ...[
              const SizedBox(height: AppSpacing.lg),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
                child: Text(
                  _lastResult!,
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Text(
                '备份包含设置、收藏、历史、插件等用户数据，不含缓存与 WebDAV 密码。'
                '插件登录凭证默认不包含，可在上方「安全」中开启。恢复后需重启应用生效。',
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

  /// 切换「备份包含插件登录凭证」。
  ///
  /// 开启是敏感操作（令牌会上传到第三方服务器），先二次确认；
  /// 关闭不需要确认。
  Future<void> _toggleIncludeCredentials(bool value) async {
    final config = ref.read(backupConfigProvider);
    if (value) {
      final ok = await showAppConfirm(
        context: context,
        title: '包含插件登录凭证？',
        message:
            '开启后，已登录插件的 token / cookie 会明文写入备份包并上传到 '
            '${config.baseUrl.isEmpty ? '你的 WebDAV 服务器' : config.baseUrl}。'
            '任何能读取该备份文件的人都能冒用你的账号。确定开启吗？',
        confirmLabel: '仍然包含',
        danger: true,
      );
      if (!ok || !mounted) return;
    }
    await ref.read(backupConfigProvider.notifier).setIncludeCredentials(value);
  }

  Widget _sectionSwitch(BackupSection section, bool selected) {
    return SettingsItem(
      icon: _sectionIcon(section),
      title: section.label,
      showChevron: false,
      trailing: Switch(
        value: selected,
        onChanged: _busy
            ? null
            : (v) => ref
                  .read(backupConfigProvider.notifier)
                  .toggleSection(section, v),
      ),
    );
  }

  IconData _sectionIcon(BackupSection section) => switch (section) {
    BackupSection.settings => Icons.tune_rounded,
    BackupSection.favorites => Icons.favorite_border_rounded,
    BackupSection.history => Icons.history_rounded,
    BackupSection.plugins => Icons.extension_rounded,
    BackupSection.playback => Icons.play_circle_outline_rounded,
    BackupSection.library => Icons.library_music_rounded,
    BackupSection.font => Icons.font_download_outlined,
  };

  /// 编辑服务器地址/用户名/密码（弹窗内表单）。
  Future<void> _editConnection() async {
    final config = ref.read(backupConfigProvider);
    final existingPwd = await BackupSecrets().readPassword();
    if (!mounted) return;
    final hasPassword = existingPwd != null && existingPwd.isNotEmpty;

    // 每次打开时同步当前配置；密码框始终留空（留空表示不修改）。
    final urlCtrl = _urlCtrl..text = config.baseUrl;
    final userCtrl = _userCtrl..text = config.username;
    final pwdCtrl = _pwdCtrl..clear();

    final result = await showAppModal<bool>(
      context: context,
      title: 'WebDAV 连接',
      body: (ctx) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: urlCtrl,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: '服务器地址',
                hintText: 'https://dav.example.com/dav/',
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            TextField(
              controller: userCtrl,
              decoration: const InputDecoration(labelText: '用户名'),
            ),
            const SizedBox(height: AppSpacing.md),
            TextField(
              controller: pwdCtrl,
              obscureText: true,
              decoration: InputDecoration(
                labelText: '密码',
                hintText: hasPassword ? '已设置，留空则不修改' : '请输入密码',
              ),
            ),
          ],
        ),
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('保存'),
        ),
      ],
    );

    // 无论保存还是取消，先取出值（控制器由 State 持有，这里不释放）。
    final newBaseUrl = urlCtrl.text.trim();
    final newUsername = userCtrl.text.trim();
    final newPassword = pwdCtrl.text;

    if (result != true || !mounted) return;

    await ref
        .read(backupConfigProvider.notifier)
        .update(config.copyWith(baseUrl: newBaseUrl, username: newUsername));
    // 密码：非空才更新（留空表示不修改）。secure storage 写失败要明确提示，
    // 否则会出现「新配置 + 旧密码」的半保存态，测试连接时报 401 误导排查。
    if (newPassword.isNotEmpty) {
      try {
        await BackupSecrets().writePassword(newPassword);
      } catch (e) {
        if (mounted) {
          TopToast.error('密码保存失败，连接测试将使用旧密码：$e');
        }
        ref.invalidate(_hasPasswordProvider);
        return;
      }
    }
    ref.invalidate(_hasPasswordProvider);
    if (mounted) TopToast.success('已保存连接配置');
  }

  Future<void> _testConnection() async {
    final config = ref.read(backupConfigProvider);
    if (!config.isConfigured) {
      TopToast.error('请先填写服务器地址与用户名');
      return;
    }
    final pwd = await _readPasswordWithPrompt();
    if (pwd == null) return;
    setState(() => _busy = true);
    try {
      await _service(config, pwd).testConnection();
      if (mounted) TopToast.success('连接成功');
    } catch (e) {
      if (mounted) TopToast.error('连接失败：${_msg(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _backup() async {
    final config = ref.read(backupConfigProvider);
    if (!config.isConfigured) {
      TopToast.error('请先填写服务器地址与用户名');
      return;
    }
    if (config.effectiveSections.isEmpty) {
      TopToast.error('请至少选择一项备份范围');
      return;
    }
    final pwd = await _readPasswordWithPrompt();
    if (pwd == null) return;
    setState(() => _busy = true);
    try {
      final bundle = await _service(config, pwd).backup();
      if (mounted) {
        setState(() {
          _lastResult = '上次备份：${bundle.contains.length} 项 · ${_formatNow()}';
        });
        TopToast.success('备份成功');
      }
    } catch (e) {
      if (mounted) TopToast.error('备份失败：${_msg(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    final config = ref.read(backupConfigProvider);
    if (!config.isConfigured) {
      TopToast.error('请先填写服务器地址与用户名');
      return;
    }
    final pwd = await _readPasswordWithPrompt();
    if (pwd == null) return;
    if (!mounted) return;

    final service = _service(config, pwd);

    // ① 先下载解析，拿到「包里实际有什么」——恢复范围必须基于真实内容，
    //    不能只看配置：包里没有的项勾了也恢复不了。
    setState(() => _busy = true);
    final BackupBundle bundle;
    try {
      bundle = await service.fetchLatest();
    } catch (e) {
      if (mounted) {
        TopToast.error('读取远端备份失败：${_msg(e)}');
        setState(() => _busy = false);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);

    await _restoreBundleFlow(
      bundle,
      sourceName: '远端',
      restore: (sections) => service.restoreBundle(bundle, sections: sections),
    );
  }

  /// 导出到本地 zip 文件。
  ///
  /// 备份范围与 WebDAV 备份共用同一份配置（[BackupConfig.effectiveSections]
  /// 与 includeCredentials），只是不经过网络：桌面端弹系统「另存为」选位置，
  /// 移动端没有另存为对话框，写到临时文件后走系统分享面板（与日志导出一致）。
  Future<void> _exportLocal() async {
    final config = ref.read(backupConfigProvider);
    if (config.effectiveSections.isEmpty) {
      TopToast.error('请至少选择一项备份范围');
      return;
    }
    setState(() => _busy = true);
    try {
      final bytes = await _localService().export(
        sections: config.effectiveSections,
        includeCredentials: config.includeCredentials,
      );
      final fileName = 'pomelo-backup-${_fileTimestamp()}.zip';
      final summary =
          '上次导出到本地：${config.effectiveSections.length} 项 · '
          '${_formatNow()}';
      if (_hasSaveDialog) {
        // 桌面端：系统「另存为」对话框，用户自己选位置。
        final location = await getSaveLocation(
          suggestedName: fileName,
          acceptedTypeGroups: const [_backupZipTypeGroup],
        );
        if (location == null || !mounted) return;
        await File(location.path).writeAsBytes(bytes, flush: true);
        if (!mounted) return;
        setState(() => _lastResult = summary);
        TopToast.success('已导出到本地文件');
      } else {
        // 移动端没有「另存为」对话框（file_selector 在 Android/iOS 上
        // 未实现 getSaveLocation）：写临时文件再弹系统分享面板，
        // 由用户在面板里选择「存储到文件」等目标位置。
        final dir = await getTemporaryDirectory();
        final file = File('${dir.path}${Platform.pathSeparator}$fileName');
        await file.writeAsBytes(bytes, flush: true);
        if (!mounted) return;
        final box = context.findRenderObject() as RenderBox?;
        final origin = box != null && box.hasSize
            ? box.localToGlobal(Offset.zero) & box.size
            : null;
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'application/zip')],
            subject: '柚子音乐备份',
            sharePositionOrigin: origin,
          ),
        );
        if (!mounted) return;
        setState(() => _lastResult = summary);
        TopToast.success('已生成备份文件');
      }
    } catch (e) {
      if (mounted) TopToast.error('导出失败：${_msg(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 从本地 zip 备份文件恢复：选文件 → 解析 → 走与远端恢复相同的范围选择、
  /// 二次确认与失败回滚流程。
  Future<void> _restoreLocal() async {
    XFile? file;
    try {
      file = await openFile(acceptedTypeGroups: const [_backupZipTypeGroup]);
    } catch (e) {
      if (mounted) TopToast.error('打开文件选择器失败：${_msg(e)}');
      return;
    }
    if (file == null || !mounted) return;

    final service = _localService();
    setState(() => _busy = true);
    final BackupBundle bundle;
    try {
      final bytes = await file.readAsBytes();
      bundle = service.decode(bytes);
    } catch (e) {
      if (mounted) {
        TopToast.error('读取备份文件失败：${_msg(e)}');
        setState(() => _busy = false);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _busy = false);

    await _restoreBundleFlow(
      bundle,
      sourceName: '本地文件',
      restore: (sections) => service.restoreBundle(bundle, sections: sections),
    );
  }

  /// 恢复流程后半段（远端与本地文件共用）：
  /// 选恢复范围 → 记住选择 → 二次确认 → 暂停写盘执行恢复 → 重建内存态。
  Future<void> _restoreBundleFlow(
    BackupBundle bundle, {
    required String sourceName,
    required Future<({List<String> written, List<String> failed})> Function(
      Set<String> sections,
    )
    restore,
  }) async {
    // ② 选恢复范围。默认预勾选「上次的恢复范围 ∩ 包内实际内容」。
    final picked = await _pickRestoreSections(bundle);
    if (picked == null || picked.isEmpty || !mounted) return;
    // 记住这次选择，下次恢复弹层直接沿用（内部会补齐联动的媒体库）。
    await ref.read(backupConfigProvider.notifier).setRestoreSections(picked);
    if (!mounted) return;

    // ③ 二次确认：明确写出会覆盖什么、本地独有的会丢。
    final labels = [
      for (final s in BackupSection.values)
        if (picked.contains(s.key)) s.label,
    ].join('、');
    final confirmed = await showAppConfirm(
      context: context,
      title: '从$sourceName恢复',
      message:
          '将用$sourceName备份**覆盖**本地以下数据：$labels。\n'
          '本地独有的收藏与历史会被删除，且不可撤销。恢复后需重启应用生效。',
      confirmLabel: '恢复',
      danger: true,
    );
    if (!confirmed || !mounted) return;

    setState(() => _busy = true);
    // 恢复期间暂停设置写盘：整个恢复要数秒，期间播放器/主题等任何 patch
    // 都会把内存里的旧全量写回，覆盖刚恢复的 settings。
    final settingsStore = ref.read(settingsStoreProvider);
    settingsStore.suspendWrites();
    try {
      final result = await restore(picked);
      if (!mounted) return;
      if (result.failed.isNotEmpty) {
        TopToast.error(
          '恢复失败 ${result.failed.length} 项（已回滚），成功 ${result.written.length} 项',
        );
        setState(
          () => _lastResult =
              '上次恢复：成功 ${result.written.length} 项 / 失败 ${result.failed.length} 项 · ${_formatNow()}',
        );
      } else {
        TopToast.success('已恢复 ${result.written.length} 项，请重启应用');
        setState(
          () =>
              _lastResult = '上次恢复：${result.written.length} 项 · ${_formatNow()}',
        );
      }
    } catch (e) {
      if (mounted) TopToast.error('恢复失败：${_msg(e)}');
    } finally {
      // 无论成功失败都要恢复写盘，并以磁盘为准重建内存副本。
      await settingsStore.resumeAndReload();
      // 恢复插件列表后让仓库重新加载（单例需先 reset，否则重组时仍拿旧内存副本）。
      PluginRepository.resetInstance();
      ref.invalidate(pluginRepositoryProvider);
      ref.invalidate(pluginListProvider);
      // 让收藏/历史/播放快照等内存态从磁盘重建，避免之后被旧值写回。
      ref.invalidate(favoritesProvider);
      ref.invalidate(historyProvider);
      // 入库仓库带有会话内的 identity 索引：不重建会继续指向恢复前的
      // tracks.id，后续收藏/入队可能写到不存在的行。
      ref.invalidate(trackLibraryRepositoryProvider);
      ref.invalidate(libraryStoreProvider);
      // 集合条目收藏与歌单同样存在媒体库里：不重建会继续显示恢复前的旧列表。
      ref.invalidate(collectionFavoritesProvider);
      ref.invalidate(playlistsProvider);
      ref.invalidate(playlistRevisionProvider);
      if (mounted) setState(() => _busy = false);
    }
  }

  LocalBackupService _localService() =>
      LocalBackupService(database: ref.read(libraryDatabaseProvider));

  /// 只有桌面端才有真正的「另存为」对话框。
  bool get _hasSaveDialog =>
      ref.read(platformCapabilitiesProvider).hasDesktopWindow;

  /// 备份文件的类型约束：三个平台各取所需字段（iOS 只认 UTI）。
  static const _backupZipTypeGroup = XTypeGroup(
    label: '备份文件',
    extensions: ['zip'],
    uniformTypeIdentifiers: ['public.zip-archive'],
    mimeTypes: ['application/zip', 'application/x-zip-compressed'],
  );

  /// 弹「选择恢复范围」：只列出包内实际包含的项，其余置灰说明。
  ///
  /// 返回选中的 section key 集合；用户取消返回 null。
  Future<Set<String>?> _pickRestoreSections(BackupBundle bundle) async {
    final available = bundle.contains.toSet();
    final config = ref.read(backupConfigProvider);
    // 预勾选 = 上次的选择 ∩ 包内实际内容；上次没选过就按默认。
    final initial = <String>{
      for (final key in config.effectiveRestoreSections)
        if (available.contains(key)) key,
    };

    final picked = <String>{...initial};
    return showAppModal<Set<String>>(
      context: context,
      title: '选择恢复范围',
      body: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final allSelected = picked.length == available.length;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SettingsItem(
                  icon: Icons.select_all_rounded,
                  title: '全选',
                  showChevron: false,
                  trailing: Checkbox(
                    tristate: true,
                    value: allSelected ? true : (picked.isEmpty ? false : null),
                    onChanged: (v) => setLocal(() {
                      picked.clear();
                      if (v == true) picked.addAll(available);
                    }),
                  ),
                  onTap: () => setLocal(() {
                    picked.clear();
                    if (!allSelected) picked.addAll(available);
                  }),
                ),
                const Divider(height: 1),
                for (final section in BackupSection.values)
                  _restoreSectionTile(section, bundle, picked, setLocal),
              ],
            ),
          );
        },
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: picked.isEmpty
              ? null
              : () => Navigator.pop(ctx, {...picked}),
          child: const Text('下一步'),
        ),
      ],
    );
  }

  /// 恢复范围弹层里的一行。包里没有的项禁用并注明。
  Widget _restoreSectionTile(
    BackupSection section,
    BackupBundle bundle,
    Set<String> picked,
    StateSetter setLocal,
  ) {
    final available = bundle.contains.contains(section.key);
    final count = bundle.countOf(section.key);
    final subtitle = !available
        ? '备份内不含此项'
        : count != null
        ? '$count 条'
        : null;
    final checked = picked.contains(section.key);
    void toggle() => setLocal(() {
      if (checked) {
        picked.remove(section.key);
      } else {
        picked.add(section.key);
      }
    });
    return SettingsItem(
      icon: _sectionIcon(section),
      title: section.label,
      subtitle: subtitle,
      showChevron: false,
      trailing: Checkbox(
        value: checked,
        onChanged: available ? (_) => toggle() : null,
      ),
      onTap: available ? toggle : null,
    );
  }

  String _msg(Object e) {
    if (e is WebDavException) return e.message;
    if (e is BackupFormatException) return e.message;
    return '$e';
  }

  String _fileTimestamp() {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${two(n.month)}${two(n.day)}-'
        '${two(n.hour)}${two(n.minute)}${two(n.second)}';
  }

  String _formatNow() {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${two(n.month)}-${two(n.day)} '
        '${two(n.hour)}:${two(n.minute)}';
  }
}
