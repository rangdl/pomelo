import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 封面并发上限的回归测试。
///
/// 背景：iOS 上同时向同一 CDN 发起多个新建连接会被系统网络栈拒绝，
/// 日志表现为同一毫秒成批的「封面下载异常 kind=连接失败」。代理必须把
/// 封面请求收进一个小并发池，而不是来多少打多少。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  /// 上游同一时刻处理中的请求峰值。
  int inFlight = 0;
  int peak = 0;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_cover_limit');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    inFlight = 0;
    peak = 0;

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      inFlight++;
      if (inFlight > peak) peak = inFlight;
      // 故意拖慢，让并发窗口足够大。
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final res = req.response;
      res.headers.contentType = ContentType('image', 'jpeg');
      res.add(List<int>.filled(4096, 7));
      await res.close();
      inFlight--;
    });

    proxy = (await MediaProxyServer.start())!;
  });

  tearDown(() async {
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('同时预取 12 张封面，上游并发不超过 3', () async {
    await Future.wait([
      for (var i = 0; i < 12; i++)
        proxy.prefetchCover('http://127.0.0.1:${upstream.port}/c$i.jpg'),
    ]);

    expect(peak, lessThanOrEqualTo(3), reason: '封面并发必须被并发池限制住');
    expect(peak, greaterThan(0), reason: '应当确实发起过请求');
  }, timeout: const Timeout(Duration(seconds: 30)));
}
