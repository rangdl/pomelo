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

/// 冷启动首次播放的回归：播放器 open 之前链接必须先取好。
///
/// 不预热时，mpv 打开代理地址后代理才开始向音源取链（含兜底，数秒），
/// mpv 等不到首字节就报 `Failed to open`——表现为「冷启动点播放失败、
/// 再点一次正常」（第二次链接已缓存）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  int resolveCount = 0;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_prefetch');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    resolveCount = 0;

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.add(List<int>.generate(4096, (i) => i % 256));
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    // 生产环境由 main() 注入链接缓存；没有它代理每次都会重新取链，
    // 也就测不出「预热后不再取链」这件事。
    MediaLinkCache.instance = await MediaLinkCache.open();
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      resolveCount++;
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/t.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('prefetchAudio 在 open 之前把链接取好，后续请求不再重复取链', () async {
    const item = Track(
      id: 'cold-start',
      title: '冷启动测试',
      trackSources: [
        TrackSource(id: 'cold-start', raw: {'_pluginId': 'p1'}),
      ],
    );
    final url = proxy.registerTrack(
      'cold-start-key',
      item: item,
      quality: '320k',
    );

    // 预热：这里必须真的向音源取一次链。
    await proxy.prefetchAudio('cold-start-key');
    expect(resolveCount, 1, reason: '预热应触发一次取链');

    // 播放器随后请求代理地址：链接已在缓存，不应再取链。
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.ok);
    } finally {
      client.close(force: true);
    }
    expect(resolveCount, 1, reason: '预取之后 open 不应再向音源取链');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('未登记的 key 预热是空操作，不会取链', () async {
    await proxy.prefetchAudio('never-registered');
    expect(resolveCount, 0);
  });
}
