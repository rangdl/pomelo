import 'dart:async';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:smb_connect/smb_connect.dart';

import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'local_file_source.dart';

/// SMB 目录项。
class SmbEntry {
  const SmbEntry({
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

/// SMB 会话抽象：把 `smb_connect` 的 `SmbConnect` 包成最小接口，便于单测注入。
abstract interface class SmbSession {
  /// 列目录（[path] 是含共享名的绝对路径，如 `/music/album`）。
  Future<List<SmbEntry>> listDir(String path);

  /// 文件元数据；不存在返回 null。
  Future<SmbEntry?> stat(String path);

  /// 读取 `[start, end)` 字节区间；[end] 为空表示到文件末尾。
  Stream<Uint8List> read(String path, {int start = 0, int? end});

  /// 关闭会话。
  Future<void> close();
}

/// 建立 [SmbSession] 的工厂（默认走 smb_connect，单测可替换）。
typedef SmbSessionFactory = Future<SmbSession> Function(
  FileSourceConfig config,
);

/// SMB 文件源：基于 smb_connect（纯 Dart，支持 SMB2/2.1）。
///
/// 路径约定：`config.host` 为主机；共享名取 `config.share`，未填时从
/// `root_path`（如 `/share/music`）的第一段解析，`config.path` 为共享内根路径。
class SmbFileSource implements FileSource {
  SmbFileSource({
    required this.id,
    required this.rootPath,
    required this.config,
    SmbSessionFactory? sessionFactory,
  }) : _share = _resolveShare(config, rootPath),
       _sessionFactory = sessionFactory ?? _defaultSessionFactory;

  @override
  final int id;

  @override
  final String rootPath;

  final FileSourceConfig config;
  final String _share;
  final SmbSessionFactory _sessionFactory;

  SmbSession? _session;

  @override
  FileSourceKind get kind => FileSourceKind.smb;

  static String _resolveShare(FileSourceConfig config, String rootPath) {
    if (config.share.isNotEmpty) return config.share;
    final fromConfig = FileSourceConfig.normalizeRelative(config.path);
    if (fromConfig.isNotEmpty) return fromConfig.split('/').first;
    final fromRoot = FileSourceConfig.normalizeRelative(rootPath);
    if (fromRoot.isNotEmpty) return fromRoot.split('/').first;
    return '';
  }

  /// 共享内的根路径（去掉共享名后的部分）。
  String get _shareRoot {
    final fromConfig = FileSourceConfig.normalizeRelative(config.path);
    if (fromConfig.isNotEmpty) {
      if (config.share.isNotEmpty) return fromConfig;
      final parts = fromConfig.split('/');
      return parts.length > 1 ? parts.sublist(1).join('/') : '';
    }
    final fromRoot = FileSourceConfig.normalizeRelative(rootPath);
    if (fromRoot.isEmpty) return '';
    final parts = fromRoot.split('/');
    return parts.length > 1 ? parts.sublist(1).join('/') : '';
  }

  String _abs(String relative) {
    final rel = FileSourceConfig.normalizeRelative(relative);
    final root = _shareRoot;
    final combined = root.isEmpty ? rel : (rel.isEmpty ? root : '$root/$rel');
    if (_share.isEmpty) {
      return combined.isEmpty ? '/' : '/$combined';
    }
    return combined.isEmpty ? '/$_share' : '/$_share/$combined';
  }

  String _relFromAbs(String abs) {
    var clean = FileSourceConfig.normalizeRelative(abs);
    // 先去掉共享名前缀（`/share/...` → `...`）。
    if (_share.isNotEmpty) {
      if (clean == _share) return '';
      if (clean.startsWith('$_share/')) {
        clean = clean.substring(_share.length + 1);
      }
    }
    final root = _shareRoot;
    if (root.isNotEmpty && clean == root) return '';
    if (root.isNotEmpty && clean.startsWith('$root/')) {
      clean = clean.substring(root.length + 1);
    }
    return clean;
  }

  Future<SmbSession> _ensureSession() async {
    final existing = _session;
    if (existing != null) return existing;
    if (config.host.isEmpty) throw StateError('SMB 缺少主机地址');
    if (_share.isEmpty) throw StateError('SMB 缺少共享名');
    final created = await _sessionFactory(config);
    _session = created;
    return created;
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
      throw StateError('SMB 文件不存在：$abs');
    }
    final total = meta.size;
    final start = range?.start ?? 0;
    final end = range?.end ?? (total - 1);
    final safeStart = total <= 0 ? 0 : start.clamp(0, total - 1);
    final safeEnd = total <= 0 ? 0 : end.clamp(safeStart, total - 1);
    return FileRangeStream(
      stream: session.read(abs, start: safeStart, end: safeEnd + 1),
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

  static Future<SmbSession> _defaultSessionFactory(
    FileSourceConfig config,
  ) async {
    final connect = await SmbConnect.connectAuth(
      host: config.host,
      username: config.username,
      password: config.password,
      domain: config.domain,
    );
    return _SmbConnectSession(connect);
  }
}

/// 默认 [SmbSession]：基于 smb_connect 的 [SmbConnect]。
class _SmbConnectSession implements SmbSession {
  _SmbConnectSession(this._connect);

  final SmbConnect _connect;

  @override
  Future<List<SmbEntry>> listDir(String path) async {
    final dir = await _connect.file(_normalizePath(path));
    if (!dir.isExists) return const <SmbEntry>[];
    final files = await _connect.listFiles(dir);
    return [
      for (final f in files)
        SmbEntry(
          name: f.name,
          size: f.size,
          mtimeMs: f.lastModified > 0 ? f.lastModified * 1000 : 0,
          isDirectory: f.isDirectory(),
        ),
    ];
  }

  @override
  Future<SmbEntry?> stat(String path) async {
    final file = await _connect.file(_normalizePath(path));
    if (!file.isExists) return null;
    return SmbEntry(
      name: file.name,
      size: file.size,
      mtimeMs: file.lastModified > 0 ? file.lastModified * 1000 : 0,
      isDirectory: file.isDirectory(),
    );
  }

  @override
  Stream<Uint8List> read(String path, {int start = 0, int? end}) async* {
    final file = await _connect.file(_normalizePath(path));
    final stream = await _connect.openRead(file, start, end);
    yield* stream;
  }

  @override
  Future<void> close() async {
    await _connect.close();
  }

  static String _normalizePath(String path) {
    final clean = path.replaceAll('\\', '/');
    return clean.startsWith('/') ? clean : '/$clean';
  }
}
