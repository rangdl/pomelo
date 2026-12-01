import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/webdav_client.dart';

import 'fake_webdav_server.dart';

void main() {
  late FakeWebDavServer server;

  setUp(() async {
    // 关掉限流的最小间隔，避免测试被节流拖慢；单测里各用例互不影响。
    WebDavClient.resetThrottleForTest(minInterval: Duration.zero);
    server = FakeWebDavServer('/dav');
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
    WebDavClient.resetThrottleForTest(
      minInterval: Duration.zero,
      maxPerWindow: 3,
    );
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

  group('MOVE 覆盖（坚果云无视 Overwrite: T）', () {
    test('目标已存在时先删再移，最终内容是新数据', () async {
      final c = client();
      await c.ensureDirectory('pomelo');
      // 第一次：正式名还不存在，MOVE 直接成功。
      await c.upload('pomelo/a.json.tmp', utf8.encode('v1'));
      await c.move('pomelo/a.json.tmp', 'pomelo/a.json');
      expect(utf8.decode(server.files['pomelo/a.json']!), 'v1');

      // 第二次：正式名已存在。服务器无视 Overwrite: T 返回 409，
      // 客户端应自动删除目标后重试——这是「备份成功一次后再备份必失败」
      // 的回归用例。
      await c.upload('pomelo/a.json.tmp', utf8.encode('v2'));
      await c.move('pomelo/a.json.tmp', 'pomelo/a.json');
      expect(utf8.decode(server.files['pomelo/a.json']!), 'v2');
      // 临时文件已被移走，不应残留。
      expect(server.files.containsKey('pomelo/a.json.tmp'), isFalse);
    });

    test('overwrite: false 时不删目标，保留 409', () async {
      final c = client();
      await c.ensureDirectory('pomelo');
      await c.upload('pomelo/b.json', utf8.encode('original'));
      await c.upload('pomelo/b.json.tmp', utf8.encode('new'));

      expect(
        () => c.move('pomelo/b.json.tmp', 'pomelo/b.json', overwrite: false),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 409),
        ),
      );
      // 目标必须原封不动。
      expect(utf8.decode(server.files['pomelo/b.json']!), 'original');
    });

    test('服务器遵守 Overwrite: T 时不多发 DELETE', () async {
      await server.stop();
      server = FakeWebDavServer('/dav', honorOverwriteOnMove: true);
      await server.start();

      final c = client();
      await c.ensureDirectory('pomelo');
      await c.upload('pomelo/c.json', utf8.encode('v1'));
      await c.upload('pomelo/c.json.tmp', utf8.encode('v2'));
      server.calls.clear();

      await c.move('pomelo/c.json.tmp', 'pomelo/c.json');
      expect(utf8.decode(server.files['pomelo/c.json']!), 'v2');
      // 一次 MOVE 就够，不该先删后移。
      expect(server.calls.where((c) => c.startsWith('DELETE')), isEmpty);
    });
  });
}
