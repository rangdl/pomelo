import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'local_file_source.dart';

/// SFTP 会话抽象：把 dartssh2 的 `SSHClient` / `SftpClient` 包成最小接口，
/// 便于单测注入假实现（真实连接依赖网络与 SSH 服务端）。
abstract interface class SftpSession {
  /// 列目录；返回文件名、大小、修改时间（毫秒）与是否目录。
  Future<List<SftpDirEntry>> listDir(String path);

  /// 文件元数据；不存在返回 null。
  Future<SftpDirEntry?> stat(String path);

  /// 读取文件区间；[length] 为空表示到文件末尾。
  Stream<Uint8List> read(String path, {int offset = 0, int? length});

  /// 关闭会话。
  Future<void> close();
}

/// SFTP 目录项。
class SftpDirEntry {
  const SftpDirEntry({
    required this.name,
    required this.size,
    required this.mtimeMs,
    required this.isDirectory,
  });

  final String name;
  final int size;
  final int mtimeMs;
  final bool isDirectory;
}

/// 建立 [SftpSession] 的工厂（默认走 dartssh2，单测可替换）。
typedef SftpSessionFactory = Future<SftpSession> Function(
  FileSourceConfig config,
);

/// SFTP 文件源：基于 dartssh2（纯 Dart，支持 Windows / Android / iOS）。
class SftpFileSource implements FileSource {
  SftpFileSource({
    required this.id,
    required this.rootPath,
    required this.config,
    SftpSessionFactory? sessionFactory,
  }) : _sessionFactory = sessionFactory ?? _defaultSessionFactory;

  @override
  final int id;

  @override
  final String rootPath;

  final FileSourceConfig config;
  final SftpSessionFactory _sessionFactory;

  SftpSession? _session;

  @override
  FileSourceKind get kind => FileSourceKind.sftp;

  Future<SftpSession> _ensureSession() async {
    final existing = _session;
    if (existing != null) return existing;
    final created = await _sessionFactory(config);
    _session = created;
    return created;
  }

  String _abs(String relative) {
    final root = FileSourceConfig.normalizeRelative(config.path);
    final rel = FileSourceConfig.normalizeRelative(relative);
    if (root.isEmpty) return rel.isEmpty ? '/' : '/$rel';
    if (rel.isEmpty) return '/$root';
    return '/$root/$rel';
  }

  String _relFromAbs(String abs) {
    final root = FileSourceConfig.normalizeRelative(config.path);
    final clean = FileSourceConfig.normalizeRelative(abs);
    if (root.isNotEmpty && clean == root) return '';
    if (root.isNotEmpty && clean.startsWith('$root/')) {
      return clean.substring(root.length + 1);
    }
    return clean;
  }

  @override
  Stream<FileEntry> list({
    required String path,
    bool recursive = false,
  }) async* {
    final session = await _ensureSession();
    final queue = <String>[path];
    final seen = <String>{};
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      if (!seen.add(current)) continue;
      final dirAbs = _abs(current);
      final items = await session.listDir(dirAbs);
      for (final item in items) {
        if (item.name == '.' || item.name == '..') continue;
        final rel = _relFromAbs(
          dirAbs == '/' ? '/${item.name}' : '$dirAbs/${item.name}',
        );
        if (rel.isEmpty) continue;
        yield FileEntry(
          path: rel,
          size: item.isDirectory ? 0 : item.size,
          mtimeMs: item.mtimeMs,
          isDirectory: item.isDirectory,
        );
        if (recursive && item.isDirectory) {
          queue.add(rel);
        }
      }
    }
  }

  @override
  Future<FileEntry?> stat(String path) async {
    final session = await _ensureSession();
    final item = await session.stat(_abs(path));
    if (item == null) return null;
    return FileEntry(
      path: FileSourceConfig.normalizeRelative(path),
      size: item.isDirectory ? 0 : item.size,
      mtimeMs: item.mtimeMs,
      isDirectory: item.isDirectory,
    );
  }

  @override
  Future<FileRangeStream> openRead(String path, {ByteRange? range}) async {
    final session = await _ensureSession();
    final abs = _abs(path);
    final meta = await session.stat(abs);
    if (meta == null) {
      throw FileSystemException('文件不存在', abs);
    }
    final total = meta.size;
    final start = range?.start ?? 0;
    final end = range?.end ?? (total - 1);
    final safeStart = total <= 0 ? 0 : start.clamp(0, total - 1);
    final safeEnd = total <= 0 ? 0 : end.clamp(safeStart, total - 1);
    final length = total <= 0 ? 0 : safeEnd - safeStart + 1;
    return FileRangeStream(
      stream: session.read(abs, offset: safeStart, length: length),
      totalLength: total,
      contentType: audioMimeTypeOfExtension(p.extension(path).toLowerCase()),
    );
  }

  @override
  Future<void> testConnection() async {
    final session = await _ensureSession();
    await session.listDir(_abs(''));
  }

  @override
  Future<void> close() async {
    final session = _session;
    _session = null;
    if (session != null) await session.close();
  }

  static Future<SftpSession> _defaultSessionFactory(
    FileSourceConfig config,
  ) async {
    if (config.host.isEmpty) throw StateError('SFTP 缺少主机地址');
    final port = config.port ?? 22;
    final socket = await SSHSocket.connect(
      config.host,
      port,
      timeout: const Duration(seconds: 15),
    );
    final client = SSHClient(
      socket,
      username: config.username,
      onPasswordRequest: config.password.isEmpty ? null : () => config.password,
    );
    try {
      await client.authenticated;
      final sftp = await client.sftp();
      return _DartSftpSession(client, sftp);
    } catch (_) {
      client.close();
      rethrow;
    }
  }
}

/// 默认 [SftpSession]：基于 dartssh2 的 [SSHClient] + [SftpClient]。
class _DartSftpSession implements SftpSession {
  _DartSftpSession(this._client, this._sftp);

  final SSHClient _client;
  final SftpClient _sftp;

  @override
  Future<List<SftpDirEntry>> listDir(String path) async {
    final names = await _sftp.listdir(path);
    return [
      for (final n in names)
        SftpDirEntry(
          name: n.filename,
          size: n.attr.size ?? 0,
          mtimeMs: (n.attr.modifyTime ?? 0) * 1000,
          isDirectory: n.attr.mode?.type == SftpFileType.directory,
        ),
    ];
  }

  @override
  Future<SftpDirEntry?> stat(String path) async {
    try {
      final attrs = await _sftp.stat(path);
      final name = path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '';
      return SftpDirEntry(
        name: name,
        size: attrs.size ?? 0,
        mtimeMs: (attrs.modifyTime ?? 0) * 1000,
        isDirectory: attrs.mode?.type == SftpFileType.directory,
      );
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return null;
      rethrow;
    }
  }

  @override
  Stream<Uint8List> read(String path, {int offset = 0, int? length}) async* {
    final file = await _sftp.open(path);
    try {
      if (length == null) {
        yield* file.read(offset: offset);
      } else if (length > 0) {
        yield* file.read(offset: offset, length: length);
      }
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> close() async {
    await _sftp.close();
    _client.close();
  }
}
