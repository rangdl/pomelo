import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'local_file_source.dart';

/// NFS 目录项。
class NfsEntry {
  const NfsEntry({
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

/// NFS 会话抽象：便于单测注入假实现（真实实现走 ONC RPC）。
abstract interface class NfsSession {
  /// 列目录；[path] 是相对导出根的路径。
  Future<List<NfsEntry>> listDir(String path);

  /// 文件元数据；不存在返回 null。
  Future<NfsEntry?> stat(String path);

  /// 读取 `[start, end]` 字节区间（闭区间）。
  Stream<Uint8List> read(String path, {int start = 0, int? end});

  /// 关闭会话。
  Future<void> close();
}

/// 建立 [NfsSession] 的工厂（默认走 ONC RPC，单测可替换）。
typedef NfsSessionFactory = Future<NfsSession> Function(
  FileSourceConfig config,
);

/// NFS 文件源：最小 NFSv3 客户端（MOUNT + LOOKUP/GETATTR/READ/READDIR）。
///
/// 没有现成的纯 Dart NFS 包，这里直接按 RFC 1813 手写最小子集，只覆盖只读
/// 浏览与 Range 读取，不做写操作。`config.path` 是 NFS 导出路径（MOUNT 的
/// dirpath），相对路径从导出根解析。
class NfsFileSource implements FileSource {
  NfsFileSource({
    required this.id,
    required this.rootPath,
    required this.config,
    NfsSessionFactory? sessionFactory,
    int portmapperPort = 111,
  }) : _sessionFactory =
           sessionFactory ??
           ((config) => _defaultSessionFactory(config, portmapperPort));

  @override
  final int id;

  @override
  final String rootPath;

  final FileSourceConfig config;
  final NfsSessionFactory _sessionFactory;

  NfsSession? _session;

  @override
  FileSourceKind get kind => FileSourceKind.nfs;

  Future<NfsSession> _ensureSession() async {
    final existing = _session;
    if (existing != null) return existing;
    if (config.host.isEmpty) throw StateError('NFS 缺少主机地址');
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
    final queue = <String>[FileSourceConfig.normalizeRelative(path)];
    final seen = <String>{};
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      if (!seen.add(current)) continue;
      final items = await session.listDir(current);
      for (final item in items) {
        if (item.name == '.' || item.name == '..') continue;
        final rel = current.isEmpty ? item.name : '$current/${item.name}';
        yield FileEntry(
          path: rel,
          size: item.isDirectory ? 0 : item.size,
          mtimeMs: item.mtimeMs,
          isDirectory: item.isDirectory,
        );
        if (recursive && item.isDirectory) queue.add(rel);
      }
    }
  }

  @override
  Future<FileEntry?> stat(String path) async {
    final session = await _ensureSession();
    final rel = FileSourceConfig.normalizeRelative(path);
    final item = await session.stat(rel);
    if (item == null) return null;
    return FileEntry(
      path: rel,
      size: item.isDirectory ? 0 : item.size,
      mtimeMs: item.mtimeMs,
      isDirectory: item.isDirectory,
    );
  }

  @override
  Future<FileRangeStream> openRead(String path, {ByteRange? range}) async {
    final session = await _ensureSession();
    final rel = FileSourceConfig.normalizeRelative(path);
    final meta = await session.stat(rel);
    if (meta == null) {
      throw FileSystemException('NFS 文件不存在', rel);
    }
    final total = meta.size;
    final start = range?.start ?? 0;
    final end = range?.end ?? (total - 1);
    final safeStart = total <= 0 ? 0 : start.clamp(0, total - 1);
    final safeEnd = total <= 0 ? 0 : end.clamp(safeStart, total - 1);
    return FileRangeStream(
      stream: session.read(rel, start: safeStart, end: safeEnd),
      totalLength: total,
      contentType: audioMimeTypeOfExtension(p.extension(path).toLowerCase()),
    );
  }

  @override
  Future<void> testConnection() async {
    final session = await _ensureSession();
    await session.listDir('');
  }

  @override
  Future<void> close() async {
    final session = _session;
    _session = null;
    if (session != null) await session.close();
  }

  static Future<NfsSession> _defaultSessionFactory(
    FileSourceConfig config, [
    int portmapperPort = 111,
  ]) async {
    final session = _RpcNfsSession(
      host: config.host,
      port: config.port,
      portmapperPort: portmapperPort,
    );
    await session.connect(exportPath: config.path);
    return session;
  }
}

// ---------------------------------------------------------------------------
// ONC RPC / NFSv3 最小实现
// ---------------------------------------------------------------------------

const int _rpcVersion = 2;
const int _msgCall = 0;
const int _msgReply = 1;
const int _authSys = 1;
const int _authNone = 0;
const int _programPortmap = 100000;
const int _programMount = 100005;
const int _programNfs = 100003;
const int _mountVersion = 3;
const int _nfsVersion = 3;
const int _procGetPort = 3;
const int _procMount = 1;
const int _procGetAttr = 1;
const int _procLookup = 3;
const int _procRead = 6;
const int _procReadDir = 16;

/// 基于 TCP ONC RPC 的 NFSv3 会话。
class _RpcNfsSession implements NfsSession {
  _RpcNfsSession({required this.host, int? port, this.portmapperPort = 111})
    : _nfsPortHint = port ?? 2049;

  final String host;
  final int _nfsPortHint;

  /// portmapper 端口（默认 111；测试可注入本地假服务端口）。
  final int portmapperPort;

  Socket? _socket;

  /// 主连接（[_socket]）复用的字节流迭代器；同一 Socket 只能 listen 一次。
  StreamIterator<List<int>>? _iterator;

  /// 读取记录时跨帧/跨调用残留的未消费字节。
  List<int> _pending = <int>[];
  int _xid = 1;
  Uint8List? _rootFh;
  int? _mountPort;
  int? _nfsPort;
  final int _uid = 0;
  final int _gid = 0;

  /// 按 RPC 调用串行化，避免响应串号。
  Future<void> _chain = Future<void>.value();

  Future<void> connect({required String exportPath}) async {
    await _resetMainReader();
    _socket = await Socket.connect(
      host,
      _nfsPortHint,
      timeout: const Duration(seconds: 15),
    );
    try {
      _mountPort = await _getPort(
        program: _programMount,
        version: _mountVersion,
        protocol: 6, // TCP
      );
      _nfsPort = await _getPort(
        program: _programNfs,
        version: _nfsVersion,
        protocol: 6,
      );
      final path = exportPath.trim().isEmpty ? '/' : exportPath.trim();
      final mountFh = await _mount(path);
      _rootFh = mountFh;
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<int> _getPort({
    required int program,
    required int version,
    required int protocol,
  }) async {
    final args = _XdrWriter()
      ..u32(program)
      ..u32(version)
      ..u32(protocol)
      ..u32(0);
    final reply = await _call(
      _programPortmap,
      2,
      _procGetPort,
      args.takeBytes(),
      port: portmapperPort,
    );
    // `_sendAndReceive` 已剥离 RPC 头与 accept_stat，这里直接读 GETPORT 结果。
    final port = _XdrReader(reply).u32();
    if (port == 0) {
      throw StateError('NFS 端口映射失败：程序 $program 未注册');
    }
    return port;
  }

  Future<Uint8List> _mount(String dirPath) async {
    final args = _XdrWriter()..string(dirPath);
    final reply = await _call(
      _programMount,
      _mountVersion,
      _procMount,
      args.takeBytes(),
      port: _mountPort ?? 111,
    );
    final reader = _XdrReader(reply);
    final status = reader.u32();
    if (status != 0) {
      throw StateError('NFS MOUNT 失败（status=$status）');
    }
    return reader.opaque();
  }

  /// 发送一次 NFS 调用，返回状态码与状态码之后的回复体（reader 已越过 status）。
  Future<({int status, Uint8List body})> _nfsCallRaw(
    int proc,
    List<int> args,
  ) async {
    final reply = await _call(
      _programNfs,
      _nfsVersion,
      proc,
      args,
      port: _nfsPort ?? _nfsPortHint,
    );
    final reader = _XdrReader(reply);
    final status = reader.u32();
    return (
      status: status,
      body: Uint8List.fromList(reply.sublist(reader.offset)),
    );
  }

  /// 发送 NFS 调用；status 不在 [allowStatuses] 中时抛 [StateError]，
  /// 否则返回状态码之后的回复体（调用方自行解析）。
  Future<Uint8List> _nfsCall(
    int proc,
    List<int> args, {
    Set<int> allowStatuses = const <int>{},
  }) async {
    final result = await _nfsCallRaw(proc, args);
    if (result.status != 0 && !allowStatuses.contains(result.status)) {
      throw StateError('NFS 调用失败（proc=$proc, status=${result.status}）');
    }
    return result.body;
  }

  Future<Uint8List> _call(
    int program,
    int version,
    int proc,
    List<int> args, {
    required int port,
  }) {
    final completer = Completer<Uint8List>();
    _chain = _chain.then((_) async {
      try {
        final result = await _sendAndReceive(
          program,
          version,
          proc,
          args,
          port: port,
        );
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<Uint8List> _sendAndReceive(
    int program,
    int version,
    int proc,
    List<int> args, {
    required int port,
  }) async {
    // 若端口与当前连接不同（portmapper 在 111），单独建短连接。
    final current = _socket;
    Socket socket;
    var owned = false;
    if (current != null && port == _nfsPortHint) {
      socket = current;
    } else if (current != null && port == _nfsPort && _nfsPort != null) {
      socket = current;
    } else {
      socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 15),
      );
      owned = true;
    }
    try {
      final xid = _xid++;
      final writer = _XdrWriter()
        ..u32(xid)
        ..u32(_msgCall)
        ..u32(_rpcVersion)
        ..u32(program)
        ..u32(version)
        ..u32(proc);
      // AUTH_SYS 凭据（uid/gid 默认 0，匿名只读）。
      final cred = _XdrWriter()
        ..u32(0)
        ..string('pomelo')
        ..u32(_uid)
        ..u32(_gid)
        ..u32(0);
      final credBytes = cred.takeBytes();
      writer
        ..u32(_authSys)
        ..u32(credBytes.length)
        ..bytes(credBytes);
      // AUTH_NONE verifier。
      writer
        ..u32(_authNone)
        ..u32(0);
      writer.bytes(args);
      final payload = writer.takeBytes();
      final frame = _XdrWriter()
        ..u32(0x80000000 | payload.length)
        ..bytes(payload);
      socket.add(frame.takeBytes());
      await socket.flush();

      final replyBytes = await _readRecord(socket);
      final reader = _XdrReader(replyBytes);
      final rxid = reader.u32();
      if (rxid != xid) {
        throw StateError('RPC 响应 xid 不匹配');
      }
      final msgType = reader.u32();
      if (msgType != _msgReply) {
        throw StateError('RPC 响应类型错误（$msgType）');
      }
      final replyStat = reader.u32();
      if (replyStat != 0) {
        throw StateError('RPC 调用被拒绝（stat=$replyStat）');
      }
      reader.u32(); // verf flavor
      final verfLen = reader.u32();
      reader.skip(verfLen);
      final acceptStat = reader.u32();
      if (acceptStat != 0) {
        throw StateError('RPC 接收失败（accept_stat=$acceptStat）');
      }
      return Uint8List.fromList(replyBytes.sublist(reader.offset));
    } finally {
      if (owned) {
        await socket.close();
      }
    }
  }

  /// 清理主连接上的持久读取器（取消订阅并丢弃残留字节）。
  Future<void> _resetMainReader() async {
    final iterator = _iterator;
    _iterator = null;
    _pending = <int>[];
    if (iterator != null) {
      try {
        await iterator.cancel();
      } catch (_) {
        // Socket 已关闭时取消失败无需处理。
      }
    }
  }

  Future<Uint8List> _readRecord(Socket socket) async {
    // 主连接复用持久 iterator：同一 Socket 不能重复 listen，且上一次读取
    // 可能已经多读到下一帧的开头，必须保留在 `_pending` 里。
    // 短连接（portmapper/mount 等非主 socket）每次新建 iterator 并在 finally 取消。
    final isMain = identical(socket, _socket);
    final iterator = isMain
        ? (_iterator ??= StreamIterator<List<int>>(socket))
        : StreamIterator<List<int>>(socket);
    var pending = isMain ? _pending : <int>[];
    if (isMain) _pending = pending;

    Future<void> fill() async {
      if (!await iterator.moveNext()) {
        throw StateError('RPC 连接已关闭');
      }
      pending.addAll(iterator.current);
    }

    Future<List<int>> take(int n) async {
      while (pending.length < n) {
        await fill();
      }
      final out = pending.sublist(0, n);
      pending = pending.sublist(n);
      return out;
    }

    try {
      final builder = BytesBuilder(copy: false);
      while (true) {
        final header = await take(4);
        final word =
            (header[0] << 24) |
            (header[1] << 16) |
            (header[2] << 8) |
            header[3];
        final last = (word & 0x80000000) != 0;
        final length = word & 0x7fffffff;
        if (length > 0) {
          final body = await take(length);
          builder.add(body);
        }
        if (last) break;
      }
      return builder.takeBytes();
    } finally {
      if (isMain) {
        _pending = pending;
      } else {
        await iterator.cancel();
      }
    }
  }

  Future<Uint8List> _lookupFh(String path) async {
    final root = _rootFh;
    if (root == null) throw StateError('NFS 未连接');
    final parts = FileSourceConfig.normalizeRelative(path)
        .split('/')
        .where((s) => s.isNotEmpty);
    var fh = root;
    for (final name in parts) {
      final args = _XdrWriter()
        ..opaque(fh)
        ..string(name);
      // LOOKUP 允许 NFS3ERR_NOENT(2)：此时回复体只有目录 post_op_attr，
      // 直接返回空 fh 表示路径不存在。
      final result = await _nfsCallRaw(_procLookup, args.takeBytes());
      if (result.status == 2) return Uint8List(0);
      if (result.status != 0) {
        throw StateError('NFS LOOKUP 失败（name=$name, status=${result.status}）');
      }
      final reader = _XdrReader(result.body);
      final present = reader.readBool();
      if (!present) return Uint8List(0);
      fh = reader.opaque();
    }
    return fh;
  }

  Future<Map<String, Object?>> _attrsOf(String path) async {
    final fh = await _lookupFh(path);
    if (fh.isEmpty) return const <String, Object?>{};
    final args = _XdrWriter()..opaque(fh);
    final result = await _nfsCallRaw(_procGetAttr, args.takeBytes());
    if (result.status == 2) return const <String, Object?>{};
    if (result.status != 0) {
      throw StateError('NFS GETATTR 失败（status=${result.status}）');
    }
    final reader = _XdrReader(result.body);
    return _readFattr(reader);
  }

  Map<String, Object?> _readFattr(_XdrReader reader) {
    final type = reader.u32();
    reader.u32(); // mode
    reader.u32(); // nlink
    reader.u32(); // uid
    reader.u32(); // gid
    final size = reader.u64();
    reader.u64(); // used
    reader.u32(); // rdev major
    reader.u32(); // rdev minor
    reader.u64(); // fsid
    reader.u64(); // fileid
    reader.u32();
    reader.u32(); // atime
    final mtimeSec = reader.u32();
    reader.u32(); // mtime nsec
    reader.u32();
    reader.u32(); // ctime
    return {'isDir': type == 2, 'size': size, 'mtimeMs': mtimeSec * 1000};
  }

  @override
  Future<List<NfsEntry>> listDir(String path) async {
    final fh = await _lookupFh(path);
    if (fh.isEmpty) throw StateError('NFS 目录不存在：$path');
    final args = _XdrWriter()
      ..opaque(fh)
      ..u64(0) // cookie
      ..fixed(8) // cookieverf
      ..u32(8192); // count
    final body = await _nfsCall(_procReadDir, args.takeBytes());
    final reader = _XdrReader(body);
    // post_op_attr
    if (reader.readBool()) _readFattr(reader);
    reader.skip(8); // cookieverf
    final entries = <NfsEntry>[];
    while (true) {
      final follows = reader.readBool();
      if (!follows) break;
      reader.u64(); // fileid
      final name = reader.string();
      reader.u64(); // cookie
      entries.add(
        NfsEntry(name: name, size: 0, mtimeMs: 0, isDirectory: false),
      );
    }
    reader.readBool(); // eof
    // 补充每个条目的元数据（类型/大小/修改时间）。
    final out = <NfsEntry>[];
    for (final e in entries) {
      if (e.name == '.' || e.name == '..') continue;
      final childPath = path.isEmpty ? e.name : '$path/${e.name}';
      final attrs = await _attrsOf(childPath);
      if (attrs.isEmpty) continue;
      out.add(
        NfsEntry(
          name: e.name,
          size: attrs['size'] as int? ?? 0,
          mtimeMs: attrs['mtimeMs'] as int? ?? 0,
          isDirectory: attrs['isDir'] as bool? ?? false,
        ),
      );
    }
    return out;
  }

  @override
  Future<NfsEntry?> stat(String path) async {
    final attrs = await _attrsOf(path);
    if (attrs.isEmpty) return null;
    final name = path.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '';
    return NfsEntry(
      name: name,
      size: attrs['size'] as int? ?? 0,
      mtimeMs: attrs['mtimeMs'] as int? ?? 0,
      isDirectory: attrs['isDir'] as bool? ?? false,
    );
  }

  @override
  Stream<Uint8List> read(String path, {int start = 0, int? end}) async* {
    final fh = await _lookupFh(path);
    if (fh.isEmpty) throw StateError('NFS 文件不存在：$path');
    final total = end == null ? null : end - start + 1;
    var offset = start;
    var remaining = total;
    const chunk = 64 * 1024;
    while (remaining == null || remaining > 0) {
      final count = remaining == null
          ? chunk
          : (remaining < chunk ? remaining : chunk);
      if (count <= 0) break;
      final args = _XdrWriter()
        ..opaque(fh)
        ..u64(offset)
        ..u32(count);
      final body = await _nfsCall(_procRead, args.takeBytes());
      final reader = _XdrReader(body);
      if (reader.readBool()) _readFattr(reader);
      final readCount = reader.u32();
      final eof = reader.readBool();
      final data = reader.opaque();
      if (readCount > 0 && data.isNotEmpty) {
        yield data;
        offset += readCount;
        if (remaining != null) remaining -= readCount;
      }
      if (eof || readCount == 0) break;
    }
  }

  @override
  Future<void> close() async {
    final socket = _socket;
    _socket = null;
    _rootFh = null;
    await _resetMainReader();
    if (socket != null) {
      await socket.close();
    }
  }
}

/// 极简 XDR 写入器。
class _XdrWriter {
  final BytesBuilder _builder = BytesBuilder(copy: false);

  void u32(int v) {
    _builder.add([
      (v >> 24) & 0xff,
      (v >> 16) & 0xff,
      (v >> 8) & 0xff,
      v & 0xff,
    ]);
  }

  void u64(int v) {
    u32((v >> 32) & 0xffffffff);
    u32(v & 0xffffffff);
  }

  void bytes(List<int> data) {
    _builder.add(data);
    final pad = (4 - (data.length % 4)) % 4;
    if (pad > 0) _builder.add(List<int>.filled(pad, 0));
  }

  void opaque(List<int> data) {
    u32(data.length);
    bytes(data);
  }

  void fixed(int length) {
    _builder.add(List<int>.filled(length, 0));
  }

  void string(String value) {
    final encoded = value.codeUnits.isEmpty ? <int>[] : _utf8(value);
    opaque(encoded);
  }

  static List<int> _utf8(String value) => Uint8List.fromList(
    value.runes.expand((r) {
      if (r < 0x80) return [r];
      if (r < 0x800) return [0xc0 | (r >> 6), 0x80 | (r & 0x3f)];
      if (r < 0x10000) {
        return [0xe0 | (r >> 12), 0x80 | ((r >> 6) & 0x3f), 0x80 | (r & 0x3f)];
      }
      return [
        0xf0 | (r >> 18),
        0x80 | ((r >> 12) & 0x3f),
        0x80 | ((r >> 6) & 0x3f),
        0x80 | (r & 0x3f),
      ];
    }).toList(),
  );

  Uint8List takeBytes() => _builder.takeBytes();
}

/// 极简 XDR 读取器。
class _XdrReader {
  _XdrReader(this._data);

  final Uint8List _data;
  int offset = 0;

  int u32() {
    final v =
        (_data[offset] << 24) |
        (_data[offset + 1] << 16) |
        (_data[offset + 2] << 8) |
        _data[offset + 3];
    offset += 4;
    return v;
  }

  int u64() {
    final hi = u32();
    final lo = u32();
    return (hi << 32) | lo;
  }

  bool readBool() => u32() != 0;

  void skip(int n) => offset += n;

  Uint8List opaque() {
    final len = u32();
    final out = Uint8List.fromList(_data.sublist(offset, offset + len));
    offset += len;
    final pad = (4 - (len % 4)) % 4;
    offset += pad;
    return out;
  }

  String string() {
    final len = u32();
    final text = String.fromCharCodes(_data.sublist(offset, offset + len));
    offset += len;
    final pad = (4 - (len % 4)) % 4;
    offset += pad;
    return text;
  }
}
