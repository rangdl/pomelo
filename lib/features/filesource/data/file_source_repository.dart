import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../../library/data/database.dart';
import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'file_source_secrets.dart';
import 'local_file_source.dart';

/// 文件源配置仓库：`file_sources` 表的增删改查与 `FileSource` 实例构建。
///
/// 凭据不落库：密码只存 [FileSourceSecrets]（系统钥匙串），`credential_ref`
/// 是钥匙串键名；`config_json` 只保留非敏感配置。
///
/// 实例复用：网络文件源持长连接（HttpClient / SSH / SMB / NFS 会话），
/// 通过 [openSource] 按 `id + 配置指纹` 缓存，配置变更或删除时关闭旧实例。
class FileSourceRepository {
  FileSourceRepository(this._db, {FileSourceSecrets? secrets})
    : _secrets = secrets ?? FileSourceSecrets();

  final LibraryDatabase _db;
  final FileSourceSecrets _secrets;

  /// 实例缓存：`id → (配置指纹, 实例)`。
  final Map<int, ({String fingerprint, FileSource source})> _instances = {};

  /// 进程内自增序号：同毫秒连续创建同 kind 文件源也不会撞 uid UNIQUE。
  static int _uidSeq = 0;

  static final Random _random = Random.secure();

  /// 生成唯一的文件源 uid（`file-source:<时间戳>:<kind>:<随机>:<序号>`）。
  static String _newFileSourceUid(int now, String kind) {
    final random = _random.nextInt(1 << 32).toRadixString(16);
    return 'file-source:$now:$kind:$random:${_uidSeq++}';
  }

  /// 列出全部文件源配置（按 priority 升序、id 升序）。
  Future<List<FileSourceRow>> list() async {
    return (_db.select(_db.fileSources)..orderBy([
          (s) => OrderingTerm.asc(s.priority),
          (s) => OrderingTerm.asc(s.id),
        ]))
        .get();
  }

  /// 按 id 读一条配置。
  Future<FileSourceRow?> getById(int id) async {
    return (_db.select(
      _db.fileSources,
    )..where((s) => s.id.equals(id))).getSingleOrNull();
  }

  /// 新增文件源配置，返回新行 id。
  ///
  /// [password] 非空时写入系统钥匙串并把键名存进 `credential_ref`，
  /// 不写进 `config_json`。
  Future<int> create({
    required FileSourceKind kind,
    required String name,
    required String rootPath,
    Map<String, dynamic> config = const {},
    String? password,
    String? credentialRef,
    int priority = 0,
    bool enabled = true,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final uid = _newFileSourceUid(now, kind.wire);
    var ref = credentialRef;
    if (password != null && password.isNotEmpty) {
      ref ??= FileSourceSecrets.refForUid(uid);
      await _secrets.writePassword(ref, password);
    }
    return _db
        .into(_db.fileSources)
        .insert(
          FileSourcesCompanion.insert(
            uid: uid,
            kind: kind.wire,
            name: name.trim().isEmpty ? kind.label : name.trim(),
            rootPath: rootPath.trim(),
            configJson: Value(
              FileSourceConfig.stripSensitive(jsonEncode(config)),
            ),
            credentialRef: Value(ref),
            enabled: Value(enabled),
            priority: Value(priority),
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  /// 更新文件源配置（只更新传入的非空字段）。
  ///
  /// [password] 非空时写入系统钥匙串（沿用已有 `credential_ref` 或新建），
  /// 传空则保持原凭据不变。
  Future<void> update(
    int id, {
    String? name,
    String? rootPath,
    Map<String, dynamic>? config,
    String? password,
    String? credentialRef,
    bool? enabled,
    int? priority,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    var ref = credentialRef;
    if (password != null && password.isNotEmpty) {
      final existing = await getById(id);
      ref ??=
          existing?.credentialRef ??
          FileSourceSecrets.refForUid(existing?.uid ?? '');
      await _secrets.writePassword(ref, password);
    }
    await (_db.update(_db.fileSources)..where((s) => s.id.equals(id))).write(
      FileSourcesCompanion(
        name: name == null ? const Value.absent() : Value(name),
        rootPath: rootPath == null ? const Value.absent() : Value(rootPath),
        configJson: config == null
            ? const Value.absent()
            : Value(FileSourceConfig.stripSensitive(jsonEncode(config))),
        credentialRef: ref == null ? const Value.absent() : Value(ref),
        enabled: enabled == null ? const Value.absent() : Value(enabled),
        priority: priority == null ? const Value.absent() : Value(priority),
        updatedAt: Value(now),
      ),
    );
    await closeSource(id);
  }

  /// 删除文件源配置（`files` 与 `track_sources` 随外键级联删除）。
  Future<void> delete(int id) async {
    final row = await getById(id);
    await (_db.delete(_db.fileSources)..where((s) => s.id.equals(id))).go();
    await closeSource(id);
    final ref = row?.credentialRef;
    if (ref != null && ref.isNotEmpty) {
      await _secrets.deletePassword(ref);
    }
  }

  /// 记录最近一次扫描时间。
  Future<void> markScanned(int id, DateTime at) async {
    await (_db.update(_db.fileSources)..where((s) => s.id.equals(id))).write(
      FileSourcesCompanion(
        lastScanAt: Value(at.millisecondsSinceEpoch),
        updatedAt: Value(at.millisecondsSinceEpoch),
      ),
    );
  }

  /// 确保存在一个本地目录文件源（归档/旧数据兼容用），返回其 id。
  Future<int> ensureDefaultLocal() async {
    final rows =
        await (_db.select(_db.fileSources)
              ..where((s) => s.kind.equals(FileSourceKind.local.wire))
              ..orderBy([(s) => OrderingTerm.asc(s.id)])
              ..limit(1))
            .get();
    if (rows.isNotEmpty) return rows.first.id;
    final now = DateTime.now().millisecondsSinceEpoch;
    return _db
        .into(_db.fileSources)
        .insert(
          FileSourcesCompanion.insert(
            uid: _newFileSourceUid(now, FileSourceKind.local.wire),
            kind: FileSourceKind.local.wire,
            name: '本地目录',
            rootPath: '',
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  /// 按配置行构建可用的 [FileSource] 实例；当前支持 `local`。
  ///
  /// 网络文件源（webdav / sftp / smb / nfs）由调用方通过注册表注入，
  /// 未注册时抛 [UnsupportedError]。
  FileSource buildSource(FileSourceRow row) {
    final kind = FileSourceKind.fromWire(row.kind);
    switch (kind) {
      case FileSourceKind.local:
        return LocalFileSource(id: row.id, rootPath: row.rootPath);
      case null:
        throw StateError('未知的文件源类型：${row.kind}');
      case FileSourceKind.webdav:
      case FileSourceKind.sftp:
      case FileSourceKind.smb:
      case FileSourceKind.nfs:
        final factory = sourceFactories[kind.wire];
        if (factory == null) {
          throw UnsupportedError('尚未支持的文件源类型：${kind.label}');
        }
        return factory(row);
    }
  }

  /// 按配置行取可复用的 [FileSource] 实例（缓存命中时直接返回）。
  ///
  /// 密码从系统钥匙串读取并只在内存中合并进配置；配置或凭据变化时
  /// 关闭旧实例再重建，避免长连接泄漏。
  Future<FileSource> openSource(FileSourceRow row) async {
    final password = await _passwordFor(row);
    final fingerprint = _fingerprintOf(row, password);
    final cached = _instances[row.id];
    if (cached != null && cached.fingerprint == fingerprint) {
      return cached.source;
    }
    if (cached != null) {
      await _closeQuietly(cached.source);
      _instances.remove(row.id);
    }
    final effectiveRow = password.isEmpty
        ? row
        : row.copyWith(
            configJson: FileSourceConfig.withPassword(row.configJson, password),
          );
    final source = buildSource(effectiveRow);
    _instances[row.id] = (fingerprint: fingerprint, source: source);
    return source;
  }

  /// 按 id 取可复用实例；不存在或已禁用返回 null。
  Future<FileSource?> openSourceById(
    int id, {
    bool requireEnabled = true,
  }) async {
    final row = await getById(id);
    if (row == null || (requireEnabled && !row.enabled)) return null;
    return openSource(row);
  }

  /// 关闭并移除某条文件源缓存的实例（配置更新/删除时调用）。
  Future<void> closeSource(int id) async {
    final cached = _instances.remove(id);
    if (cached != null) await _closeQuietly(cached.source);
  }

  /// 关闭全部缓存实例（应用退出/测试清理用）。
  Future<void> closeAll() async {
    final all = _instances.values.toList();
    _instances.clear();
    for (final item in all) {
      await _closeQuietly(item.source);
    }
  }

  Future<String> _passwordFor(FileSourceRow row) async {
    final ref = row.credentialRef;
    if (ref == null || ref.isEmpty) return '';
    return await _secrets.readPassword(ref) ?? '';
  }

  static String _fingerprintOf(FileSourceRow row, String password) =>
      '${row.uid}|${row.kind}|${row.rootPath}|${row.configJson}|'
      '${row.credentialRef ?? ''}|$password';

  Future<void> _closeQuietly(FileSource source) async {
    try {
      await source.close();
    } catch (_) {
      // 关闭失败不阻塞配置变更或后续请求。
    }
  }

  /// 可扩展的文件源工厂注册表（网络文件源模块注册自身）。
  static final Map<String, FileSource Function(FileSourceRow)> sourceFactories =
      {};

  /// 注册某类文件源的构建函数。
  static void registerFactory(
    FileSourceKind kind,
    FileSource Function(FileSourceRow row) factory,
  ) {
    sourceFactories[kind.wire] = factory;
  }
}
