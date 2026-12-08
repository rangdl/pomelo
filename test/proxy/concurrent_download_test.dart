import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 并发拉同一个 cacheKey：保证只有一条请求写盘，最终缓存文件完整可读，
/// 不会因两个 sink 同时写同一 `.downloading` 而损坏。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 恢复真实 HttpClient：binding 默认会把 HTTP 一律变成 400 假响应，
  // 而这里要打本地上游 HttpServer。
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(200 * 1024, (i) => i % 256);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_concurrent');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      // 慢一点吐数据，让两条代理请求有机会并发写。
      res.add(audioBytes.sublist(0, 64 * 1024));
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      res.add(audioBytes.sublist(64 * 1024));
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/track.mp3',
        const {'x': 'y'},
        true,
      );
    };
  });

  tearDown(() async {
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('并发两条请求同一 cacheKey：缓存文件最终完整', () async {
    const item = Track(
      id: 'song-1',
      title: 'song-1',
      trackSources: [
        TrackSource(id: 'song-1', raw: {'_pluginId': 'p1'}),
      ],
    );
    final url = proxy.registerTrack('k1', item: item, quality: '320k');

    Future<int> fetch() async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        final bytes = await res.fold<int>(0, (n, chunk) => n + chunk.length);
        return bytes;
      } finally {
        client.close(force: true);
      }
    }

    // 并发打两条。
    final results = await Future.wait([fetch(), fetch()]);
    expect(results.every((n) => n == audioBytes.length), isTrue);

    // 等写盘与归档落定。
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // 再次请求应命中本地缓存，且返回完整长度。
    final again = await fetch();
    expect(again, audioBytes.length);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
