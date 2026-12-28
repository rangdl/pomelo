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

/// 长时间后台后「复播 404 / 封面空白」的回归测试。
///
/// 早期根因是代理的登记表用 LRU 淘汰，当前曲目与当前封面会被浏览列表
/// 产生的新封面挤出。现在地址改为由音乐信息自描述（`/media?type=...`），
/// 不再有登记表淘汰；这些用例继续守住「长时间运行后原地址仍可用」以及
/// 「封面瞬时失败后能恢复」两条行为。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(64 * 1024, (i) => i % 256);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_lru');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      if (req.uri.path.endsWith('.jpg')) {
        res.headers.contentType = ContentType('image', 'jpeg');
        res.add(List<int>.filled(2048, 7));
      } else {
        res.headers.contentType = ContentType('audio', 'mpeg');
        res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        res.contentLength = audioBytes.length;
        res.add(audioBytes);
      }
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/track.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const item = Track(
    title: 'lru-song',
    trackSources: [
      TrackSource(id: 'lru-song', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('反复生成大量封面地址后，曲目原地址仍可拉流', () async {
    final streamUrl = proxy.registerTrack(
      'lru-key',
      item: item,
      quality: '320k',
    );

    // 模拟长时间浏览列表：不断生成新封面地址，同时当前曲目被反复登记。
    // 地址由曲目信息自描述，不会被封面请求挤出。
    for (var i = 0; i < 400; i++) {
      proxy.coverUrl('http://127.0.0.1:${upstream.port}/c$i.jpg');
      proxy.registerTrack('lru-key', item: item, quality: '320k');
    }

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(streamUrl));
      final res = await req.close();
      final bytes = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      expect(res.statusCode, HttpStatus.ok);
      expect(bytes.length, audioBytes.length);
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('大量生成其它封面地址后，当前封面地址仍可拉取', () async {
    final cover = 'http://127.0.0.1:${upstream.port}/current.jpg';
    final coverUrl = proxy.coverUrl(cover);
    for (var i = 0; i < 300; i++) {
      proxy.coverUrl('http://127.0.0.1:${upstream.port}/other$i.jpg');
      // 反复看到当前封面；地址自描述，不依赖登记顺序。
      proxy.coverUrl(cover);
    }

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(coverUrl));
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.ok);
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('prefetchCover 会清掉瞬时失败负缓存，让封面恢复', () async {
    // 上游先返回 500 模拟瞬时失败，再恢复 200。
    var fail = true;
    final flaky = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => flaky.close(force: true));
    flaky.listen((req) async {
      final res = req.response;
      if (fail) {
        res.statusCode = HttpStatus.internalServerError;
      } else {
        res.headers.contentType = ContentType('image', 'jpeg');
        res.add(List<int>.filled(2048, 7));
      }
      await res.close();
    });

    final remote = 'http://127.0.0.1:${flaky.port}/recover.jpg';
    final url = proxy.coverUrl(remote);

    Future<int> fetch() async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    expect(await fetch(), HttpStatus.notFound);
    // 负缓存冷却期内直接 404。
    expect(await fetch(), HttpStatus.notFound);

    fail = false;
    await proxy.prefetchCover(remote);
    expect(await fetch(), HttpStatus.ok);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('直链缓存被淘汰后，同一地址仍会重新下载而不是 404', () async {
    final remote = 'http://127.0.0.1:${upstream.port}/direct.mp3';
    final url = proxy.streamUrl('direct-key', remote, null);

    Future<int> fetch() async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        client.close(force: true);
      }
    }

    expect(await fetch(), HttpStatus.ok);
    // 模拟缓存被容量清理 / 手动清除：直链应回源重新下载。
    await proxy.evictAudio('direct-key');
    expect(await fetch(), HttpStatus.ok);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('归档覆盖指向的本地文件被删后，原地址回退到缓存/取链', () async {
    final streamUrl = proxy.registerTrack(
      'archived-key',
      item: item,
      quality: '320k',
    );
    final missing = '${tmp.path}/gone/archived.mp3';
    proxy.switchToLocalFile('archived-key', missing);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(streamUrl));
      final res = await req.close();
      final bytes = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      expect(res.statusCode, HttpStatus.ok);
      expect(bytes.length, audioBytes.length);
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(seconds: 30)));
}
