import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/data/database.dart';
import '../../library/domain/library_task_result.dart';
import '../../library/presentation/library_task_providers.dart';
import '../../library/presentation/local_library_providers.dart';
import '../../plugins/presentation/library_providers.dart';
import '../data/file_source_config.dart';
import '../data/file_source_repository.dart';
import '../domain/file_source.dart';

/// 文件源设置页：管理本地目录 / SMB / WebDAV / NFS / SFTP 文件源。
class FileSourcesScreen extends ConsumerStatefulWidget {
  const FileSourcesScreen({super.key});

  @override
  ConsumerState<FileSourcesScreen> createState() => _FileSourcesScreenState();
}

class _FileSourcesScreenState extends ConsumerState<FileSourcesScreen> {
  /// 正在扫描的文件源 id。
  final Set<int> _scanning = {};

  @override
  Widget build(BuildContext context) {
    final sources = ref.watch(fileSourceListProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('文件源')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('文件源'),
            sources.when(
              data: (rows) => GroupCard(
                children: [
                  if (rows.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(AppSpacing.lg),
                      child: Text('还没有文件源。添加本地目录或网络文件源后，扫描即可把音乐入库。'),
                    ),
                  for (final row in rows) _sourceItem(row),
                  SettingsItem(
                    icon: Icons.add_rounded,
                    title: '添加文件源',
                    subtitle: '本地目录、SMB、WebDAV、NFS 或 SFTP',
                    onTap: () => context.push('/settings/file-sources/edit'),
                  ),
                ],
              ),
              loading: () => const Padding(
                padding: EdgeInsets.all(AppSpacing.lg),
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (e, _) => Padding(
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Text('读取文件源失败：$e'),
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('说明'),
            const GroupCard(
              children: [
                Padding(
                  padding: EdgeInsets.all(AppSpacing.lg),
                  child: Text(
                    '文件源是宿主内置的文件协议层，扫描后音乐直接进入本地媒体库，'
                    '播放时由本地代理按 Range 转发，不经过插件运行时。',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _sourceItem(FileSourceRow row) {
    final kind = FileSourceKind.fromWire(row.kind);
    final lastScan = row.lastScanAt == null
        ? '尚未扫描'
        : '上次扫描：${_formatTime(row.lastScanAt!)}';
    return SettingsItem(
      icon: _iconOf(kind),
      title: row.name,
      subtitle:
          '${kind?.label ?? row.kind} · ${row.rootPath.isEmpty ? '未设置路径' : row.rootPath}\n$lastScan',
      showChevron: false,
      trailing: Switch(
        value: row.enabled,
        onChanged: (v) => _setEnabled(row, v),
      ),
      onTap: () => _showActions(row),
    );
  }

  IconData _iconOf(FileSourceKind? kind) => switch (kind) {
    FileSourceKind.local => Icons.folder_rounded,
    FileSourceKind.smb => Icons.lan_rounded,
    FileSourceKind.webdav => Icons.cloud_queue_rounded,
    FileSourceKind.nfs => Icons.storage_rounded,
    FileSourceKind.sftp => Icons.terminal_rounded,
    null => Icons.folder_outlined,
  };

  String _formatTime(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  Future<void> _setEnabled(FileSourceRow row, bool value) async {
    final repo = ref.read(fileSourceRepositoryProvider);
    try {
      await repo.update(row.id, enabled: value);
      ref.invalidate(fileSourceListProvider);
    } catch (e) {
      if (mounted) TopToast.error('更新失败：$e');
    }
  }

  Future<void> _showActions(FileSourceRow row) async {
    final scanResult = ref
        .read(libraryTaskResultsProvider)
        .where((r) => r.key == _scanKeyOf(row.id))
        .firstOrNull;
    await showAppModal<void>(
      context: context,
      title: row.name,
      body: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${FileSourceKind.fromWire(row.kind)?.label ?? row.kind} · ${row.rootPath}',
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            row.lastScanAt == null
                ? '尚未扫描'
                : '上次扫描：${_formatTime(row.lastScanAt!)}',
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () {
            Navigator.pop(ctx);
            context.push('/settings/file-sources/edit', extra: row);
          },
          child: const Text('编辑'),
        ),
        TextButton(
          onPressed: () {
            Navigator.pop(ctx);
            _testConnection(row);
          },
          child: const Text('测试连接'),
        ),
        TextButton(
          onPressed: _scanning.contains(row.id)
              ? null
              : () {
                  Navigator.pop(ctx);
                  _scan(row);
                },
          child: const Text('扫描'),
        ),
        if (scanResult != null)
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              context.push('/library-task-result', extra: scanResult);
            },
            child: const Text('上次扫描结果'),
          ),
        TextButton(
          onPressed: () {
            Navigator.pop(ctx);
            _confirmDelete(row);
          },
          child: const Text('删除'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  /// 扫描结果的去重 key：同一文件源重扫覆盖旧结果。
  static String _scanKeyOf(int sourceId) => 'scan:$sourceId';

  Future<void> _testConnection(FileSourceRow row) async {
    try {
      final repo = ref.read(fileSourceRepositoryProvider);
      final source = await repo.openSource(row);
      await source.testConnection();
      if (mounted) TopToast.success('连接正常');
    } catch (e) {
      if (mounted) TopToast.error('连接失败：$e');
    }
  }

  Future<void> _scan(FileSourceRow row) async {
    if (_scanning.contains(row.id)) return;
    setState(() => _scanning.add(row.id));
    try {
      final repo = ref.read(fileSourceRepositoryProvider);
      final source = await repo.openSource(row);
      final scanner = await ref.read(fileScannerProvider.future);
      final result = await scanner.scan(source);
      ref.invalidate(fileSourceListProvider);
      if (!mounted) return;
      // 结果不只报个数：完整记录进任务结果页（成功 / 跳过 / 失败文件列表），
      // toast 只做摘要，点一下展开结果页。
      final task = LibraryTaskResult(
        kind: LibraryTaskKind.scan,
        key: _scanKeyOf(row.id),
        title: '扫描「${row.name}」',
        successCount: result.importedTracks,
        skippedCount: result.skippedFiles,
        failures: [
          for (final error in result.errors) LibraryTaskFailure.parse(error),
        ],
        finishedAt: DateTime.now().millisecondsSinceEpoch,
      );
      ref.read(libraryTaskResultsProvider.notifier).recordScan(task);
      refreshLocalLibrary(ref);
      final router = GoRouter.maybeOf(context);
      void openResult() => router?.push('/library-task-result', extra: task);
      if (result.errors.isEmpty) {
        TopToast.success(
          '扫描完成：新增/更新 ${result.importedTracks} 首，跳过 ${result.skippedFiles} 个',
          onTap: router == null ? null : openResult,
        );
      } else {
        TopToast.error(
          '扫描完成：新增/更新 ${result.importedTracks} 首，${result.errors.length} 个文件失败',
          onTap: router == null ? null : openResult,
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '文件源扫描失败',
        fields: {'sourceId': '${row.id}', 'kind': '$e'},
        exception: e,
      );
      if (mounted) TopToast.error('扫描失败：$e');
    } finally {
      if (mounted) setState(() => _scanning.remove(row.id));
    }
  }

  Future<void> _confirmDelete(FileSourceRow row) async {
    final ok = await showAppConfirm(
      context: context,
      title: '删除文件源',
      message: '删除「${row.name}」会同时移除它扫描出的文件清单与来源关联（已入库的曲目保留）。',
      confirmLabel: '删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await FileSourceRepository(ref.read(libraryDatabaseProvider))
          .delete(row.id);
      ref.invalidate(fileSourceListProvider);
      if (mounted) TopToast.success('已删除');
    } catch (e) {
      if (mounted) TopToast.error('删除失败：$e');
    }
  }
}

/// 文件源编辑子页面（独立页面：输入框数量由类型决定，不塞进弹层）。
class FileSourceEditScreen extends ConsumerStatefulWidget {
  const FileSourceEditScreen({super.key, this.existing});

  final FileSourceRow? existing;

  @override
  ConsumerState<FileSourceEditScreen> createState() =>
      _FileSourceEditScreenState();
}

class _FileSourceEditScreenState extends ConsumerState<FileSourceEditScreen> {
  late FileSourceKind _kind;
  late final TextEditingController _name;
  late final TextEditingController _rootPath;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _username;
  late final TextEditingController _password;
  late final TextEditingController _path;
  late final TextEditingController _share;
  late final TextEditingController _domain;

  /// 编辑时已有配置的原始 JSON，保存时保留未在表单出现的键。
  Map<String, dynamic> _existingConfig = const <String, dynamic>{};
  bool _secure = false;

  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final row = widget.existing;
    _kind = FileSourceKind.fromWire(row?.kind) ?? FileSourceKind.local;
    _name = TextEditingController(text: row?.name ?? '');
    _rootPath = TextEditingController(text: row?.rootPath ?? '');
    _existingConfig = _parseConfig(row?.configJson);
    String text(String key) {
      final v = _existingConfig[key];
      return v == null ? '' : '$v';
    }

    _host = TextEditingController(text: text('host'));
    _port = TextEditingController(text: text('port'));
    _username = TextEditingController(text: text('username'));
    _password = TextEditingController();
    _path = TextEditingController(text: text('path'));
    _share = TextEditingController(text: text('share'));
    _domain = TextEditingController(text: text('domain'));
    _secure = _existingConfig['secure'] == true;
    // 旧数据可能把密码留在 config_json 里：回显并清掉，保存时迁移进钥匙串。
    final legacy = _rawConfig(row?.configJson)['password'];
    if (legacy is String && legacy.isNotEmpty) {
      _password.text = legacy;
    }
  }

  /// 原始配置（不过滤敏感键，仅用于读取旧数据的遗留密码）。
  static Map<String, dynamic> _rawConfig(String? configJson) {
    if (configJson == null || configJson.trim().isEmpty) {
      return const <String, dynamic>{};
    }
    try {
      final decoded = jsonDecode(configJson);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final entry in decoded.entries) '${entry.key}': entry.value,
        };
      }
    } catch (_) {
      // 损坏的配置按空处理。
    }
    return const <String, dynamic>{};
  }

  static Map<String, dynamic> _parseConfig(String? configJson) {
    if (configJson == null || configJson.trim().isEmpty) {
      return const <String, dynamic>{};
    }
    try {
      final decoded = jsonDecode(configJson);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final entry in decoded.entries)
            if (!FileSourceConfig.sensitiveKeys.contains('${entry.key}'))
              '${entry.key}': entry.value,
        };
      }
    } catch (_) {
      // 损坏的配置按空处理。
    }
    return const <String, dynamic>{};
  }

  @override
  void dispose() {
    _name.dispose();
    _rootPath.dispose();
    _host.dispose();
    _port.dispose();
    _username.dispose();
    _password.dispose();
    _path.dispose();
    _share.dispose();
    _domain.dispose();
    super.dispose();
  }

  bool get _isLocal => _kind == FileSourceKind.local;

  @override
  Widget build(BuildContext context) {
    final editing = widget.existing != null;
    return Scaffold(
      appBar: AppBar(title: Text(editing ? '编辑文件源' : '添加文件源')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            GroupCard(
              children: [
                SettingsSelect<FileSourceKind>(
                  icon: Icons.category_rounded,
                  title: '类型',
                  current: _kind,
                  options: [
                    for (final k in FileSourceKind.values)
                      SelectionOption(value: k, label: k.label),
                  ],
                  onChanged: editing
                      ? (_) {}
                      : (v) => setState(() => _kind = v),
                ),
                _field(controller: _name, label: '名称', hint: _kind.label),
                if (_isLocal)
                  SettingsItem(
                    icon: Icons.folder_open_rounded,
                    title: '根目录',
                    subtitle: _rootPath.text.isEmpty
                        ? '点击选择目录'
                        : _rootPath.text,
                    onTap: _pickDirectory,
                  )
                else ...[
                  _field(controller: _host, label: '主机 / 地址'),
                  _field(
                    controller: _port,
                    label: '端口',
                    keyboardType: TextInputType.number,
                  ),
                  if (_kind == FileSourceKind.smb) ...[
                    _field(controller: _share, label: '共享名'),
                    _field(controller: _domain, label: '域（可选）'),
                  ],
                  if (_kind == FileSourceKind.webdav)
                    SettingsItem(
                      icon: Icons.lock_rounded,
                      title: '使用 HTTPS',
                      showChevron: false,
                      trailing: Switch(
                        value: _secure,
                        onChanged: (v) => setState(() => _secure = v),
                      ),
                    ),
                  _field(controller: _path, label: '根路径'),
                  _field(controller: _username, label: '用户名'),
                  _field(controller: _password, label: '密码', obscure: true),
                ],
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.page),
              child: FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(_saving ? '保存中…' : '保存'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? hint,
    TextInputType? keyboardType,
    bool obscure = false,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.xs,
      ),
      child: TextField(
        controller: controller,
        keyboardType: keyboardType,
        obscureText: obscure,
        decoration: InputDecoration(labelText: label, hintText: hint),
      ),
    );
  }

  Future<void> _pickDirectory() async {
    final picked = await getDirectoryPath(confirmButtonText: '选择此目录');
    if (picked == null || picked.trim().isEmpty) return;
    setState(() => _rootPath.text = picked);
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    final repo = ref.read(fileSourceRepositoryProvider);
    final existing = widget.existing;
    if (_isLocal) {
      if (_rootPath.text.trim().isEmpty) {
        TopToast.error('请选择根目录');
        return;
      }
    } else if (_host.text.trim().isEmpty) {
      TopToast.error('请填写主机地址');
      return;
    }
    setState(() => _saving = true);
    try {
      final config = <String, dynamic>{
        ..._existingConfig,
        if (!_isLocal) ...{
          'host': _host.text.trim(),
          if (_port.text.trim().isNotEmpty)
            'port': int.tryParse(_port.text.trim()),
          if (_path.text.trim().isNotEmpty) 'path': _path.text.trim(),
          if (_username.text.trim().isNotEmpty)
            'username': _username.text.trim(),
          if (_kind == FileSourceKind.smb) ...{
            if (_share.text.trim().isNotEmpty) 'share': _share.text.trim(),
            if (_domain.text.trim().isNotEmpty) 'domain': _domain.text.trim(),
          },
          if (_kind == FileSourceKind.webdav) 'secure': _secure,
        },
      };
      // 密码只进系统钥匙串，config_json 中不留任何敏感键。
      final password = _password.text;
      final safeConfig = FileSourceConfig.stripSensitive(jsonEncode(config));
      final rootPath = _isLocal ? _rootPath.text.trim() : _path.text.trim();
      if (existing == null) {
        await repo.create(
          kind: _kind,
          name: name.isEmpty ? _kind.label : name,
          rootPath: rootPath,
          config: _parseConfig(safeConfig),
          password: password.isEmpty ? null : password,
        );
      } else {
        await repo.update(
          existing.id,
          name: name.isEmpty ? existing.name : name,
          rootPath: rootPath,
          config: _parseConfig(safeConfig),
          password: password.isEmpty ? null : password,
        );
      }
      ref.invalidate(fileSourceListProvider);
      if (!mounted) return;
      TopToast.success(existing == null ? '已添加文件源' : '已保存');
      if (context.canPop()) context.pop();
    } catch (e) {
      if (mounted) TopToast.error('保存失败：$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}
