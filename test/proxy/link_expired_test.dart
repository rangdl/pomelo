import 'dart:async';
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

/// 链接过期回调必须带 cacheKey。
///
/// 回归：`_RemoteEntry` 构造时漏传 `cacheKey`，导致 `_proxyAudio` 里
/// `entry.cacheKey` 恒为 null。后果有两个：
/// 1. `onLinkExpired` 拿不到 key，只能退化成「猜是不是当前曲目」，
///    旧曲迟到的上报会误伤新曲的链接缓存；
/// 2. `LinkExpiredProgress` 永远不上报，UI 看不到「链接过期，重新取链」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_expired');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);

    // 上游一律回 403：模拟签名过期。
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.statusCode = HttpStatus.forbidden;
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/expired.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('上游 403 时 onLinkExpired 拿到非空 cacheKey', () async {
    const item = Track(
      id: 'song-expired',
      title: 'song-expired',
      trackSources: [
        TrackSource(id: 'song-expired', raw: {'_pluginId': 'p1'}),
      ],
    );
    final url = proxy.registerTrack('ke', item: item, quality: '320k');

    final fired = Completer<(String?, String)>();
    proxy.onLinkExpired = (cacheKey, cacheId) {
      if (!fired.isCompleted) fired.complete((cacheKey, cacheId));
    };

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      // 不等待响应体：过期分支会直接断开，这里只关心回调。
      unawaited(
        req.close().then((res) => res.drain<void>()).catchError((_) {}),
      );

      final (cacheKey, cacheId) = await fired.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => fail('上游返回 403 后没有触发 onLinkExpired'),
      );

      expect(cacheKey, isNotNull, reason: 'cacheKey 为空会让调用方退化成猜测当前曲目');
      expect(cacheKey, isNotEmpty);
      expect(cacheId, isNotEmpty);
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
