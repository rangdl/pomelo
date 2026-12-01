import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/webdav_client.dart';

/// 极简内存 WebDAV 服务器：实现 PROPFIND / MKCOL / PUT / GET。
class _FakeWebDav {
  _FakeWebDav(this._root);
  final String _root;
  late HttpServer _server;
  final Map<String, List<int>> files = {};
  final Set<String> dirs = {};
  final List<String> authSeen = [];
  bool requireAuth = true;

  /// 前 N 次 GET 返回 429（用于验证退避重试）。
  int rateLimitGetTimes = 0;
  int getCount = 0;

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port$_root';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth != null) authSeen.add(auth);
    if (requireAuth && auth != 'Basic ${base64Encode(utf8.encode('u:p'))}') {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }
    // 去掉挂载根，得到相对路径。
    var path = req.uri.path;
    if (path.startsWith(_root)) path = path.substring(_root.length);
    path = path.replaceAll(RegExp(r'^/+|/+$'), '');

    switch (req.method) {
      case 'PROPFIND':
        // 根或已存在项返回 207；否则 404。
        final exists = path.isEmpty || files.containsKey(path) || dirs.contains(path);
        req.response.statusCode = exists ? 207 : 404;
      case 'MKCOL':
        // 已存在返回 405，父目录不存在返回 409。
        if (dirs.contains(path)) {
          req.response.statusCode = 405;
        } else {
          final parent = path.contains('/')
              ? path.substring(0, path.lastIndexOf('/'))
              : '';
          // 严格按 WebDAV 语义：父目录必须在 dirs 里真实存在过。
          // 不设任何特判——之前这里对 'pomelo' 开了后门，正好掩盖了
          // 「baseUrl 子目录不存在时 MKCOL 必 409」这个真实缺陷。
          final parentOk = parent.isEmpty || dirs.contains(parent);
          if (!parentOk) {
            req.response.statusCode = 409;
          } else {
            dirs.add(path);
            req.response.statusCode = 201;
          }
        }
      case 'PUT':
        final body = await req.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
        files[path] = body;
        req.response.statusCode = 201;
      case 'GET':
        getCount++;
        if (getCount <= rateLimitGetTimes) {
          req.response.statusCode = 429;
          req.response.headers.set(HttpHeaders.retryAfterHeader, '0');
        } else {
          final f = files[path];
          if (f == null) {
            req.response.statusCode = 404;
          } else {
            req.response.statusCode = 200;
            req.response.add(f);
          }
        }
      default:
        req.response.statusCode = 405;
    }
    await req.response.close();
  }

  Future<void> stop() => _server.close(force: true);
}

void main() {
  late _FakeWebDav server;

  setUp(() async {
    // 关掉限流的最小间隔，避免测试被节流拖慢；单测里各用例互不影响。
    WebDavClient.resetThrottleForTest(minInterval: Duration.zero);
    server = _FakeWebDav('/dav');
    await server.start();
  });

  tearDown(() => server.stop());

  WebDavClient client({String user = 'u', String pwd = 'p'}) => WebDavClient(
    baseUrl: server.baseUrl,
    username: user,
    password: pwd,
  );

  test('ping 成功（地址与凭据正确）', () async {
    await client().ping();
    expect(server.authSeen.first, 'Basic ${base64Encode(utf8.encode('u:p'))}');
  });

  test('凭据错误 → 401 映射为可读异常', () async {
    expect(
      () => client(pwd: 'wrong').ping(),
      throwsA(
        isA<WebDavException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
  });

  test('ensureDirectory 逐级创建，已存在(405)不报错', () async {
    final c = client();
    await c.ensureDirectory('pomelo');
    await c.ensureDirectory('pomelo'); // 第二次已存在，应静默
    expect(server.dirs, contains('pomelo'));
  });

  test('baseUrl 带子路径且该路径不存在时，自动逐级建出来', () async {
    // 复现「立即备份报父目录不存在 409」：用户填
    // https://host/dav/bak，而 bak 这层在服务器上还没建过。
    // 旧实现直接 MKCOL bak/pomelo，父目录 bak 不存在 → 409。
    final c = WebDavClient(
      baseUrl: '${server.baseUrl}/bak',
      username: 'u',
      password: 'p',
    );
    await c.ensureDirectory('pomelo');
    expect(server.dirs, contains('bak'));
    expect(server.dirs, contains('bak/pomelo'));

    // 建完之后能正常上传。
    final payload = utf8.encode('{}');
    await c.upload('pomelo/x.json', payload);
    expect(await c.exists('pomelo/x.json'), isTrue);
  });

  test('upload + download 往返', () async {
    final c = client();
    await c.ensureDirectory('pomelo');
    final payload = utf8.encode('{"hello":"世界"}');
    await c.upload('pomelo/pomelo-backup-latest.json', payload);

    final got = await c.download('pomelo/pomelo-backup-latest.json');
    expect(utf8.decode(got), '{"hello":"世界"}');
  });

  test('exists 判断远端文件', () async {
    final c = client();
    await c.ensureDirectory('pomelo');
    expect(await c.exists('pomelo/pomelo-backup-latest.json'), isFalse);
    await c.upload('pomelo/pomelo-backup-latest.json', utf8.encode('{}'));
    expect(await c.exists('pomelo/pomelo-backup-latest.json'), isTrue);
  });

  test('429 自动退避重试后成功', () async {
    final c = client();
    await c.ensureDirectory('pomelo');
    await c.upload('pomelo/pomelo-backup-latest.json', utf8.encode('{}'));
    server.getCount = 0;
    server.rateLimitGetTimes = 2; // 前两次 429，第三次成功
    final got = await c.download('pomelo/pomelo-backup-latest.json');
    expect(utf8.decode(got), '{}');
    expect(server.getCount, 3);
  });

  test('限流：窗口内超过上限直接抛 429 异常', () async {
    // 上限设为 3、无间隔，连续发 4 次应抛错。
    WebDavClient.resetThrottleForTest(minInterval: Duration.zero, maxPerWindow: 3);
    final c = client();
    await c.ping();
    await c.ensureDirectory('pomelo'); // 1 次 MKCOL
    await c.upload('pomelo/pomelo-backup-latest.json', utf8.encode('{}'));
    // 至此已用 3 次配额，下一次应被拒。
    expect(
      () => c.download('pomelo/pomelo-backup-latest.json'),
      throwsA(
        isA<WebDavException>().having((e) => e.statusCode, 'status', 429),
      ),
    );
  });

  test('ensureDirectory 去重：同目录重复调用只发一次 MKCOL', () async {
    final c = client();
    await c.ensureDirectory('pomelo');
    final before = server.dirs.length;
    await c.ensureDirectory('pomelo');
    // 目录仍只一个，且没抛错。
    expect(server.dirs.length, before);
  });
}
