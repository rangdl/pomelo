import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/settings/data/app_update_repository.dart';
import 'package:pomelo/features/settings/domain/app_release.dart';

/// 本地 mock GitHub Release 服务器：记录收到的请求，由用例决定响应。
class _MockReleaseServer {
  _MockReleaseServer(this.handler);

  final Future<void> Function(HttpRequest req) handler;

  late HttpServer _server;
  final List<({String path, String? accept, String? userAgent})> seen = [];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      seen.add((
        path: req.uri.path,
        accept: req.headers.value(HttpHeaders.acceptHeader),
        userAgent: req.headers.value(HttpHeaders.userAgentHeader),
      ));
      try {
        await handler(req);
      } catch (_) {
        // 客户端超时/主动断开后写响应会抛错，忽略即可。
        try {
          await req.response.close();
        } catch (_) {}
      }
    });
  }

  String get apiBase => 'http://127.0.0.1:${_server.port}';

  Future<void> stop() => _server.close(force: true);
}

String _releaseBody() => jsonEncode({
  'tag_name': 'v0.17.0',
  'name': 'Pomelo 0.17.0',
  'body': '更新说明',
  'html_url': 'https://github.com/rangdl/pomelo/releases/tag/v0.17.0',
  'assets': [
    {
      'name': 'pomelo-android-arm64-v8a.apk',
      'browser_download_url': 'https://example.com/pomelo.apk',
    },
  ],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // flutter_test 默认把所有 HTTP 拦成 400；这里要连本地 mock 服务器。
    HttpOverrides.global = null;
  });

  Future<AppUpdateRepository> repoFor(
    _MockReleaseServer server, {
    Duration readTimeout = const Duration(seconds: 5),
  }) async {
    await server.start();
    addTearDown(server.stop);
    return AppUpdateRepository(
      repository: 'rangdl/pomelo',
      apiBase: server.apiBase,
      connectTimeout: const Duration(seconds: 5),
      readTimeout: readTimeout,
    );
  }

  test('请求 /repos/<owner>/<repo>/releases/latest 并解析响应', () async {
    final server = _MockReleaseServer((req) async {
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(_releaseBody());
      await req.response.close();
    });
    final repo = await repoFor(server);

    final release = await repo.fetchLatestRelease();

    expect(release.version, '0.17.0');
    expect(release.notes, '更新说明');
    expect(release.isNewerThan('0.16.1'), isTrue);
    expect(server.seen, hasLength(1));
    expect(server.seen.single.path, '/repos/rangdl/pomelo/releases/latest');
    expect(server.seen.single.accept, 'application/vnd.github+json');
    expect(server.seen.single.userAgent, 'pomelo');
  });

  test('404 给出「尚未发布或仓库不可访问」提示', () async {
    final server = _MockReleaseServer((req) async {
      req.response.statusCode = 404;
      req.response.write('{"message":"Not Found"}');
      await req.response.close();
    });
    final repo = await repoFor(server);

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '暂时无法获取最新版本，可能尚未发布或仓库不可访问',
        ),
      ),
    );
  });

  test('403 限流给出友好提示', () async {
    final server = _MockReleaseServer((req) async {
      req.response.statusCode = 403;
      req.response.write('{"message":"API rate limit exceeded"}');
      await req.response.close();
    });
    final repo = await repoFor(server);

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '更新服务请求过于频繁，请稍后再试',
        ),
      ),
    );
  });

  test('其它非 200 状态给出带状态码的提示', () async {
    final server = _MockReleaseServer((req) async {
      req.response.statusCode = 500;
      await req.response.close();
    });
    final repo = await repoFor(server);

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '检查更新失败（HTTP 500）',
        ),
      ),
    );
  });

  test('响应不是合法 JSON 时给出解析失败提示', () async {
    final server = _MockReleaseServer((req) async {
      req.response.statusCode = 200;
      req.response.write('<html>oops</html>');
      await req.response.close();
    });
    final repo = await repoFor(server);

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '更新信息解析失败，请稍后重试',
        ),
      ),
    );
  });

  test('连不上服务器时给出网络提示，不抛原始异常', () async {
    final server = _MockReleaseServer((req) async {
      await req.response.close();
    });
    await server.start();
    final apiBase = server.apiBase;
    await server.stop();

    final repo = AppUpdateRepository(
      repository: 'rangdl/pomelo',
      apiBase: apiBase,
      connectTimeout: const Duration(seconds: 2),
      readTimeout: const Duration(seconds: 2),
    );

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '无法连接更新服务器，请检查网络后重试',
        ),
      ),
    );
  });

  test('服务器迟迟不回时超时提示', () async {
    final server = _MockReleaseServer((req) async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      req.response.write(_releaseBody());
      await req.response.close();
    });
    final repo = await repoFor(
      server,
      readTimeout: const Duration(milliseconds: 120),
    );

    await expectLater(
      repo.fetchLatestRelease(),
      throwsA(
        isA<UpdateCheckException>().having(
          (e) => e.message,
          'message',
          '连接更新服务器超时，请检查网络后重试',
        ),
      ),
    );
  });
}
