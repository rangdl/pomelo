import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/filesource/data/file_source_config.dart';
import 'package:pomelo/features/filesource/data/file_source_repository.dart';
import 'package:pomelo/features/filesource/data/network_file_sources.dart';
import 'package:pomelo/features/filesource/data/nfs_file_source.dart';
import 'package:pomelo/features/filesource/data/sftp_file_source.dart';
import 'package:pomelo/features/filesource/data/smb_file_source.dart';
import 'package:pomelo/features/filesource/data/webdav_file_source.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/library/data/database.dart';

/// 网络文件源（WebDAV / SFTP / SMB / NFS）的单元测试：
/// - 每个实现都覆盖：列目录、stat、Range 读取；
/// - WebDAV 用本地 HttpServer 模拟 PROPFIND/HEAD/GET；
/// - SFTP/SMB/NFS 用可注入的会话替身验证路径映射与 Range 语义；
/// - 工厂注册表能把配置行构建成对应实现。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('WebDavFileSource', () {
    late HttpServer server;
    late int port;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('PROPFIND 列目录 + HEAD/GET Range 读取', () async {
      final fileBytes = List<int>.generate(1000, (i) => i % 251);
      String? authHeader;
      server.listen((req) async {
        authHeader ??= req.headers.value(HttpHeaders.authorizationHeader);
        final path = req.uri.path;
        if (req.method == 'PROPFIND') {
          if (path == '/music/' || path == '/music') {
            req.response.statusCode = 207;
            req.response.headers.contentType = ContentType(
              'application',
              'xml',
            );
            req.response.write('''<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/music/</d:href>
    <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/music/song.flac</d:href>
    <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>1000</d:getcontentlength><d:getlastmodified>Mon, 01 Jan 2024 00:00:00 GMT</d:getlastmodified></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/music/album/</d:href>
    <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
</d:multistatus>''');
          } else if (path == '/music/song.flac') {
            // Depth:0 的 stat 请求。
            req.response.statusCode = 207;
            req.response.headers.contentType = ContentType(
              'application',
              'xml',
            );
            req.response.write('''<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/music/song.flac</d:href>
    <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>1000</d:getcontentlength><d:getlastmodified>Mon, 01 Jan 2024 00:00:00 GMT</d:getlastmodified></d:prop></d:propstat>
  </d:response>
</d:multistatus>''');
          } else {
            req.response.statusCode = 404;
          }
          await req.response.close();
          return;
        }
        if (path == '/music/song.flac') {
          if (req.method == 'HEAD') {
            req.response.headers.contentLength = fileBytes.length;
            req.response.headers.contentType = ContentType('audio', 'flac');
            await req.response.close();
            return;
          }
          final range = req.headers.value(HttpHeaders.rangeHeader);
          if (range != null && range.startsWith('bytes=')) {
            final parts = range.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            req.response.statusCode = 206;
            req.response.headers.contentLength = end - start + 1;
            req.response.add(fileBytes.sublist(start, end + 1));
          } else {
            req.response.statusCode = 200;
            req.response.headers.contentLength = fileBytes.length;
            req.response.add(fileBytes);
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final source = WebDavFileSource(
        id: 1,
        rootPath: '/music',
        config: FileSourceConfig.parse(
          jsonEncode({
            'host': '127.0.0.1',
            'port': port,
            'path': '/music',
            'username': 'u',
            'password': 'p',
          }),
        ),
      );

      final entries = await source.list(path: '').toList();
      expect(entries.map((e) => e.path), containsAll(['song.flac', 'album']));
      final song = entries.firstWhere((e) => e.path == 'song.flac');
      expect(song.isDirectory, isFalse);
      expect(song.size, 1000);
      expect(song.mtimeMs, greaterThan(0));
      expect(entries.firstWhere((e) => e.path == 'album').isDirectory, isTrue);
      expect(authHeader, startsWith('Basic '));

      final stat = await source.stat('song.flac');
      expect(stat?.size, 1000);

      final whole = await source.openRead('song.flac');
      expect(whole.totalLength, 1000);
      expect(whole.contentType, 'audio/flac');
      final all = await whole.stream.expand((c) => c).toList();
      expect(all, fileBytes);

      final part = await source.openRead(
        'song.flac',
        range: const ByteRange(100, 199),
      );
      final bytes = await part.stream.expand((c) => c).toList();
      expect(bytes, fileBytes.sublist(100, 200));

      source.close();
    });

    test('PROPFIND 根路径前缀按路径段剥离，不误剥 music2', () async {
      server.listen((req) async {
        if (req.method == 'PROPFIND') {
          req.response.statusCode = 207;
          req.response.headers.contentType = ContentType('application', 'xml');
          req.response.write('''<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/music/</d:href>
    <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/music2/x.mp3</d:href>
    <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>10</d:getcontentlength></d:prop></d:propstat>
  </d:response>
</d:multistatus>''');
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
      final source = WebDavFileSource(
        id: 1,
        rootPath: '/music',
        config: FileSourceConfig.parse(
          jsonEncode({'host': '127.0.0.1', 'port': port, 'path': '/music'}),
        ),
      );
      final entries = await source.list(path: '').toList();
      final paths = entries.map((e) => e.path).toList();
      expect(paths, isNot(contains('2/x.mp3')));
      expect(paths, contains('music2/x.mp3'));
      await source.close();
    });

    test('HEAD 返回 405 时 openRead 回退 stat 成功读取', () async {
      final fileBytes = List<int>.generate(120, (i) => i % 251);
      server.listen((req) async {
        final path = req.uri.path;
        if (path != '/music/song.flac') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        if (req.method == 'HEAD') {
          req.response.statusCode = 405;
          await req.response.close();
          return;
        }
        if (req.method == 'PROPFIND') {
          req.response.statusCode = 207;
          req.response.headers.contentType = ContentType('application', 'xml');
          req.response.write('''<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/music/song.flac</d:href>
    <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>${fileBytes.length}</d:getcontentlength></d:prop></d:propstat>
  </d:response>
</d:multistatus>''');
          await req.response.close();
          return;
        }
        if (req.method == 'GET') {
          final range = req.headers.value(HttpHeaders.rangeHeader);
          if (range != null && range.startsWith('bytes=')) {
            final parts = range.substring(6).split('-');
            final start = int.parse(parts[0]);
            final end = int.parse(parts[1]);
            req.response.statusCode = 206;
            req.response.headers.contentLength = end - start + 1;
            req.response.add(fileBytes.sublist(start, end + 1));
          } else {
            req.response.statusCode = 200;
            req.response.headers.contentLength = fileBytes.length;
            req.response.add(fileBytes);
          }
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });
      final source = WebDavFileSource(
        id: 1,
        rootPath: '/music',
        config: FileSourceConfig.parse(
          jsonEncode({'host': '127.0.0.1', 'port': port, 'path': '/music'}),
        ),
      );
      final result = await source.openRead(
        'song.flac',
        range: const ByteRange(10, 29),
      );
      expect(result.totalLength, fileBytes.length);
      final bytes = await result.stream.expand((c) => c).toList();
      expect(bytes, fileBytes.sublist(10, 30));
      await source.close();
    });

    test('带 Range 但服务端返回 200 全量时只截取请求区间', () async {
      final fileBytes = List<int>.generate(500, (i) => i % 251);
      server.listen((req) async {
        final path = req.uri.path;
        if (path != '/music/song.flac') {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        if (req.method == 'HEAD') {
          req.response.headers.contentLength = fileBytes.length;
          await req.response.close();
          return;
        }
        if (req.method == 'GET') {
          // 故意忽略 Range，始终返回 200 + 全量。
          req.response.statusCode = 200;
          req.response.headers.contentLength = fileBytes.length;
          req.response.add(fileBytes);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });
      final source = WebDavFileSource(
        id: 1,
        rootPath: '/music',
        config: FileSourceConfig.parse(
          jsonEncode({'host': '127.0.0.1', 'port': port, 'path': '/music'}),
        ),
      );
      final result = await source.openRead(
        'song.flac',
        range: const ByteRange(100, 199),
      );
      expect(result.totalLength, fileBytes.length);
      final bytes = await result.stream.expand((c) => c).toList();
      expect(bytes, fileBytes.sublist(100, 200));
      await source.close();
    });
  });

  group('SftpFileSource', () {
    late _FakeSftpSession session;
    late SftpFileSource source;

    setUp(() {
      session = _FakeSftpSession(
        files: {
          '/music/song.flac': List<int>.generate(500, (i) => i % 251),
          '/music/sub/album.mp3': List<int>.generate(100, (i) => i % 7),
        },
      );
      source = SftpFileSource(
        id: 2,
        rootPath: '/music',
        config: FileSourceConfig.parse(
          jsonEncode({'host': 'h', 'path': '/music'}),
        ),
        sessionFactory: (config) async => session,
      );
    });

    test('列目录、stat 与 Range 读取', () async {
      final entries = await source.list(path: '', recursive: true).toList();
      expect(
        entries.map((e) => e.path),
        containsAll(['song.flac', 'sub', 'sub/album.mp3']),
      );
      final stat = await source.stat('song.flac');
      expect(stat?.size, 500);
      final range = await source.openRead(
        'song.flac',
        range: const ByteRange(10, 19),
      );
      expect(range.totalLength, 500);
      final bytes = await range.stream.expand((c) => c).toList();
      expect(bytes, session.files['/music/song.flac']!.sublist(10, 20));
      expect(await source.stat('missing.flac'), isNull);
    });
  });

  group('SmbFileSource', () {
    late _FakeSmbSession session;
    late SmbFileSource source;

    setUp(() {
      session = _FakeSmbSession(
        files: {
          '/share/music/song.flac': List<int>.generate(300, (i) => i % 251),
          '/share/music/sub/a.mp3': List<int>.generate(50, (i) => i % 3),
        },
      );
      source = SmbFileSource(
        id: 3,
        rootPath: '/share/music',
        config: FileSourceConfig.parse(
          jsonEncode({
            'host': '192.168.1.10',
            'share': 'share',
            'path': 'music',
          }),
        ),
        sessionFactory: (config) async => session,
      );
    });

    test('共享内路径映射、列目录与 Range 读取', () async {
      final entries = await source.list(path: '', recursive: true).toList();
      expect(
        entries.map((e) => e.path),
        containsAll(['song.flac', 'sub', 'sub/a.mp3']),
      );
      final stat = await source.stat('song.flac');
      expect(stat?.size, 300);
      final range = await source.openRead(
        'song.flac',
        range: const ByteRange(5, 14),
      );
      expect(range.totalLength, 300);
      final bytes = await range.stream.expand((c) => c).toList();
      expect(bytes, session.files['/share/music/song.flac']!.sublist(5, 15));
      // SMB openRead 的 end 是排他上界。
      expect(session.lastReadEnd, 15);
    });
  });

  group('NfsFileSource', () {
    late _FakeNfsSession session;
    late NfsFileSource source;

    setUp(() {
      session = _FakeNfsSession(
        files: {
          'song.flac': List<int>.generate(400, (i) => i % 251),
          'dir/x.mp3': List<int>.generate(80, (i) => i % 5),
        },
      );
      source = NfsFileSource(
        id: 4,
        rootPath: '/export',
        config: FileSourceConfig.parse(
          jsonEncode({'host': '10.0.0.1', 'path': '/export'}),
        ),
        sessionFactory: (config) async => session,
      );
    });

    test('列目录、stat 与闭区间 Range 读取', () async {
      final entries = await source.list(path: '', recursive: true).toList();
      expect(
        entries.map((e) => e.path),
        containsAll(['song.flac', 'dir', 'dir/x.mp3']),
      );
      final stat = await source.stat('song.flac');
      expect(stat?.size, 400);
      final range = await source.openRead(
        'song.flac',
        range: const ByteRange(100, 109),
      );
      expect(range.totalLength, 400);
      final bytes = await range.stream.expand((c) => c).toList();
      expect(bytes, session.files['song.flac']!.sublist(100, 110));
      expect(await source.stat('missing.flac'), isNull);
    });

    test('真实 RPC 假服务器：同一连接多次调用、portmap 端口解析、NOENT 跳过', () async {
      final fake = await _FakeNfsServer.start(
        files: {'song.flac': List<int>.generate(300, (i) => i % 251)},
      );
      addTearDown(fake.close);
      final source = NfsFileSource(
        id: 5,
        rootPath: '/export',
        config: FileSourceConfig.parse(
          jsonEncode({
            'host': '127.0.0.1',
            'port': fake.nfsPort,
            'path': '/export',
          }),
        ),
        portmapperPort: fake.portmapperPort,
      );
      addTearDown(source.close);

      // 1. connect + 连续多次 RPC（READDIR / 多次 LOOKUP+GETATTR）都走主连接。
      final entries = await source.list(path: '').toList();
      // ghost 在 LOOKUP 返回 NOENT(2)，应被跳过而不抛错。
      expect(entries.map((e) => e.path), contains('song.flac'));
      expect(entries.map((e) => e.path), isNot(contains('ghost')));
      final song = entries.firstWhere((e) => e.path == 'song.flac');
      expect(song.size, 300);

      // 2. portmap GETPORT 解析正确：MOUNT 发到了 portmap 返回的 mount 端口。
      expect(fake.mountPort, isNot(fake.nfsPort));
      expect(fake.mountRequests, greaterThanOrEqualTo(1));
      expect(fake.nfsRequests, greaterThan(1));

      // 3. 不存在的路径 stat 返回 null，read 正常读取。
      expect(await source.stat('missing.flac'), isNull);
      final range = await source.openRead(
        'song.flac',
        range: const ByteRange(10, 19),
      );
      expect(range.totalLength, 300);
      final bytes = await range.stream.expand((c) => c).toList();
      expect(bytes, List<int>.generate(300, (i) => i % 251).sublist(10, 20));
    });
  });

  group('工厂注册', () {
    test('registerNetworkFileSources 注册四种网络类型并可构建', () async {
      FileSourceRepository.sourceFactories.clear();
      registerNetworkFileSources();
      for (final kind in [
        FileSourceKind.webdav,
        FileSourceKind.sftp,
        FileSourceKind.smb,
        FileSourceKind.nfs,
      ]) {
        expect(
          FileSourceRepository.sourceFactories.containsKey(kind.wire),
          isTrue,
        );
      }
      final db = LibraryDatabase.memory();
      addTearDown(db.close);
      final repo = FileSourceRepository(db);
      final id = await repo.create(
        kind: FileSourceKind.webdav,
        name: 'w',
        rootPath: '/music',
        config: const {'host': '127.0.0.1', 'path': '/music'},
      );
      final row = await repo.getById(id);
      expect(row, isNotNull);
      final source = repo.buildSource(row!);
      expect(source, isA<WebDavFileSource>());
      expect(source.kind, FileSourceKind.webdav);
    });
  });
}

class _FakeSftpSession implements SftpSession {
  _FakeSftpSession({required this.files});
  final Map<String, List<int>> files;

  @override
  Future<List<SftpDirEntry>> listDir(String path) async {
    final prefix = path.endsWith('/') ? path : '$path/';
    final names = <String, bool>{};
    for (final key in files.keys) {
      if (!key.startsWith(prefix)) continue;
      final rest = key.substring(prefix.length);
      final idx = rest.indexOf('/');
      if (idx < 0) {
        names[rest] = false;
      } else {
        names[rest.substring(0, idx)] = true;
      }
    }
    return [
      for (final e in names.entries)
        SftpDirEntry(
          name: e.key,
          size: e.value ? 0 : (files['$prefix${e.key}']?.length ?? 0),
          mtimeMs: 1000,
          isDirectory: e.value,
        ),
    ];
  }

  @override
  Future<SftpDirEntry?> stat(String path) async {
    final data = files[path];
    if (data != null) {
      return SftpDirEntry(
        name: path.split('/').last,
        size: data.length,
        mtimeMs: 1000,
        isDirectory: false,
      );
    }
    return null;
  }

  @override
  Stream<Uint8List> read(String path, {int offset = 0, int? length}) async* {
    final data = files[path]!;
    final end = length == null ? data.length : offset + length;
    yield Uint8List.fromList(data.sublist(offset, end));
  }

  @override
  Future<void> close() async {}
}

class _FakeSmbSession implements SmbSession {
  _FakeSmbSession({required this.files});
  final Map<String, List<int>> files;
  int? lastReadEnd;

  @override
  Future<List<SmbEntry>> listDir(String path) async {
    final prefix = path.endsWith('/') ? path : '$path/';
    final names = <String, bool>{};
    for (final key in files.keys) {
      if (!key.startsWith(prefix)) continue;
      final rest = key.substring(prefix.length);
      final idx = rest.indexOf('/');
      if (idx < 0) {
        names[rest] = false;
      } else {
        names[rest.substring(0, idx)] = true;
      }
    }
    return [
      for (final e in names.entries)
        SmbEntry(
          name: e.key,
          size: e.value ? 0 : (files['$prefix${e.key}']?.length ?? 0),
          mtimeMs: 1000,
          isDirectory: e.value,
        ),
    ];
  }

  @override
  Future<SmbEntry?> stat(String path) async {
    final data = files[path];
    if (data != null) {
      return SmbEntry(
        name: path.split('/').last,
        size: data.length,
        mtimeMs: 1000,
        isDirectory: false,
      );
    }
    return null;
  }

  @override
  Stream<Uint8List> read(String path, {int start = 0, int? end}) async* {
    lastReadEnd = end;
    final data = files[path]!;
    final stop = end ?? data.length;
    yield Uint8List.fromList(data.sublist(start, stop));
  }

  @override
  Future<void> close() async {}
}

class _FakeNfsSession implements NfsSession {
  _FakeNfsSession({required this.files});
  final Map<String, List<int>> files;

  @override
  Future<List<NfsEntry>> listDir(String path) async {
    final prefix = path.isEmpty ? '' : '$path/';
    final names = <String, bool>{};
    for (final key in files.keys) {
      if (!key.startsWith(prefix)) continue;
      final rest = key.substring(prefix.length);
      final idx = rest.indexOf('/');
      if (idx < 0) {
        names[rest] = false;
      } else {
        names[rest.substring(0, idx)] = true;
      }
    }
    return [
      for (final e in names.entries)
        NfsEntry(
          name: e.key,
          size: e.value ? 0 : (files['$prefix${e.key}']?.length ?? 0),
          mtimeMs: 1000,
          isDirectory: e.value,
        ),
    ];
  }

  @override
  Future<NfsEntry?> stat(String path) async {
    final data = files[path];
    if (data != null) {
      return NfsEntry(
        name: path.split('/').last,
        size: data.length,
        mtimeMs: 1000,
        isDirectory: false,
      );
    }
    return null;
  }

  @override
  Stream<Uint8List> read(String path, {int start = 0, int? end}) async* {
    final data = files[path]!;
    final stop = end ?? data.length - 1;
    yield Uint8List.fromList(data.sublist(start, stop + 1));
  }

  @override
  Future<void> close() async {}
}

// ---------------------------------------------------------------------------
// 最小假 NFSv3 / portmap / mount RPC 服务器（真实 TCP + ONC RPC 记录分帧）
// ---------------------------------------------------------------------------

class _FakeNfsServer {
  _FakeNfsServer._(this._portmapper, this._mount, this._nfs, this.files);

  final ServerSocket _portmapper;
  final ServerSocket _mount;
  final ServerSocket _nfs;
  final Map<String, List<int>> files;

  int get portmapperPort => _portmapper.port;
  int get mountPort => _mount.port;
  int get nfsPort => _nfs.port;

  int mountRequests = 0;
  int nfsRequests = 0;

  /// 假文件句柄：root = [0x01]，文件 = [0x02, ...名字字节]。
  static List<int> _rootFh() => [0x01];
  static List<int> _fileFh(String name) => [0x02, ...utf8.encode(name)];

  static Future<_FakeNfsServer> start({
    required Map<String, List<int>> files,
  }) async {
    final portmapper = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final mount = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final nfs = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = _FakeNfsServer._(portmapper, mount, nfs, files);
    portmapper.listen((socket) => server._serve(socket, server._handlePortmap));
    mount.listen((socket) => server._serve(socket, server._handleMount));
    nfs.listen((socket) => server._serve(socket, server._handleNfs));
    return server;
  }

  Future<void> close() async {
    await _portmapper.close();
    await _mount.close();
    await _nfs.close();
  }

  Future<void> _serve(
    Socket socket,
    Future<List<int>> Function(_RpcCall call) handler,
  ) async {
    final reader = _ConnReader(socket);
    try {
      while (true) {
        final record = await reader.readRecord();
        if (record == null) break;
        final call = _RpcCall.parse(record);
        final result = await handler(call);
        final reply = _XdrOut()
          ..u32(call.xid)
          ..u32(1) // MSG_REPLY
          ..u32(0) // MSG_ACCEPTED
          ..u32(0) // verf flavor AUTH_NONE
          ..u32(0) // verf length
          ..u32(0) // accept_stat SUCCESS
          ..bytes(result);
        final payload = reply.takeBytes();
        final frame = _XdrOut()
          ..u32(0x80000000 | payload.length)
          ..bytes(payload);
        socket.add(frame.takeBytes());
        await socket.flush();
      }
    } catch (_) {
      // 连接断开属正常结束。
    } finally {
      await socket.close();
    }
  }

  Future<List<int>> _handlePortmap(_RpcCall call) async {
    // GETPORT(program, version, protocol, port) → port
    final r = _XdrIn(call.args);
    final program = r.u32();
    r.u32();
    r.u32();
    r.u32();
    final port = switch (program) {
      100005 => mountPort,
      100003 => nfsPort,
      _ => 0,
    };
    return (_XdrOut()..u32(port)).takeBytes();
  }

  Future<List<int>> _handleMount(_RpcCall call) async {
    mountRequests++;
    final r = _XdrIn(call.args);
    final dirPath = r.string();
    if (dirPath != '/export' && dirPath != '/') {
      return (_XdrOut()..u32(13)).takeBytes(); // MNT3ERR_ACCES
    }
    final out = _XdrOut()
      ..u32(0)
      ..opaque(_rootFh());
    return out.takeBytes();
  }

  Future<List<int>> _handleNfs(_RpcCall call) async {
    nfsRequests++;
    switch (call.proc) {
      case 3: // LOOKUP
        final r = _XdrIn(call.args);
        final fh = r.opaque();
        final name = r.string();
        if (_sameBytes(fh, _rootFh()) && files.containsKey(name)) {
          final out = _XdrOut()
            ..u32(0)
            ..u32(1)
            ..opaque(_fileFh(name))
            ..u32(1)
            .._fattr(isDir: false, size: files[name]!.length);
          return out.takeBytes();
        }
        // NFS3ERR_NOENT(2) + post_op_attr（目录属性）。
        final out = _XdrOut()
          ..u32(2)
          ..u32(1)
          .._fattr(isDir: true, size: 0);
        return out.takeBytes();
      case 1: // GETATTR
        final r = _XdrIn(call.args);
        final fh = r.opaque();
        final out = _XdrOut();
        if (_sameBytes(fh, _rootFh())) {
          out
            ..u32(0)
            .._fattr(isDir: true, size: 0);
        } else if (fh.length > 1 && fh[0] == 0x02) {
          final name = utf8.decode(fh.sublist(1));
          final data = files[name];
          if (data == null) {
            out.u32(2);
          } else {
            out
              ..u32(0)
              .._fattr(isDir: false, size: data.length);
          }
        } else {
          out.u32(2);
        }
        return out.takeBytes();
      case 6: // READ
        final r = _XdrIn(call.args);
        final fh = r.opaque();
        final offset = r.u64();
        final count = r.u32();
        if (fh.length <= 1 || fh[0] != 0x02) {
          return (_XdrOut()..u32(2)).takeBytes();
        }
        final data = files[utf8.decode(fh.sublist(1))];
        if (data == null) return (_XdrOut()..u32(2)).takeBytes();
        final start = offset.clamp(0, data.length);
        final stop = (start + count).clamp(start, data.length);
        final chunk = data.sublist(start, stop);
        final out = _XdrOut()
          ..u32(0)
          ..u32(0) // post_op_attr 无
          ..u32(chunk.length)
          ..u32(stop >= data.length ? 1 : 0)
          ..opaque(chunk);
        return out.takeBytes();
      case 16: // READDIR
        final out = _XdrOut()
          ..u32(0)
          ..u32(1)
          .._fattr(isDir: true, size: 0)
          ..fixed(8); // cookieverf
        var cookie = 1;
        final names = [...files.keys, 'ghost'];
        for (final name in names) {
          out
            ..u32(1)
            ..u64(cookie)
            ..string(name)
            ..u64(cookie);
          cookie++;
        }
        out
          ..u32(0) // 列表结束
          ..u32(1); // eof
        return out.takeBytes();
      default:
        return (_XdrOut()..u32(10004)).takeBytes(); // NFS3ERR_NOTSUPP
    }
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

class _RpcCall {
  _RpcCall({
    required this.xid,
    required this.program,
    required this.version,
    required this.proc,
    required this.args,
  });

  final int xid;
  final int program;
  final int version;
  final int proc;
  final List<int> args;

  static _RpcCall parse(List<int> record) {
    final r = _XdrIn(record);
    final xid = r.u32();
    r.u32(); // MSG_CALL
    r.u32(); // rpcvers
    final program = r.u32();
    final version = r.u32();
    final proc = r.u32();
    // cred
    r.u32();
    final credLen = r.u32();
    r.skip((credLen + 3) ~/ 4 * 4);
    // verifier
    r.u32();
    final verfLen = r.u32();
    r.skip((verfLen + 3) ~/ 4 * 4);
    final args = record.sublist(r.offset);
    return _RpcCall(
      xid: xid,
      program: program,
      version: version,
      proc: proc,
      args: args,
    );
  }
}

class _ConnReader {
  _ConnReader(this._socket);
  final Socket _socket;
  StreamIterator<List<int>>? _iterator;
  List<int> _pending = <int>[];

  Future<List<int>?> readRecord() async {
    final iterator = _iterator ??= StreamIterator<List<int>>(_socket);
    Future<void> fill() async {
      if (!await iterator.moveNext()) {
        throw StateError('closed');
      }
      _pending.addAll(iterator.current);
    }

    Future<List<int>> take(int n) async {
      while (_pending.length < n) {
        await fill();
      }
      final out = _pending.sublist(0, n);
      _pending = _pending.sublist(n);
      return out;
    }

    final builder = <int>[];
    try {
      while (true) {
        final header = await take(4);
        final word =
            (header[0] << 24) |
            (header[1] << 16) |
            (header[2] << 8) |
            header[3];
        final last = (word & 0x80000000) != 0;
        final length = word & 0x7fffffff;
        if (length > 0) builder.addAll(await take(length));
        if (last) break;
      }
    } catch (_) {
      return null;
    }
    return builder;
  }
}

class _XdrOut {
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

  void string(String value) => opaque(utf8.encode(value));

  void fixed(int length) => _builder.add(List<int>.filled(length, 0));

  void _fattr({required bool isDir, required int size}) {
    u32(isDir ? 2 : 1); // type
    u32(0); // mode
    u32(1); // nlink
    u32(0); // uid
    u32(0); // gid
    u64(size); // size
    u64(size); // used
    u32(0); // rdev major
    u32(0); // rdev minor
    u64(1); // fsid
    u64(1); // fileid
    u32(1700000000); // atime sec
    u32(0); // atime nsec
    u32(1700000000); // mtime sec
    u32(0); // mtime nsec
    u32(1700000000); // ctime sec
    u32(0); // ctime nsec
  }

  Uint8List takeBytes() => _builder.takeBytes();
}

class _XdrIn {
  _XdrIn(List<int> data) : _data = Uint8List.fromList(data);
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

  void skip(int n) => offset += n;

  Uint8List opaque() {
    final len = u32();
    final out = Uint8List.fromList(_data.sublist(offset, offset + len));
    offset += len;
    offset += (4 - (len % 4)) % 4;
    return out;
  }

  String string() => utf8.decode(opaque());
}
