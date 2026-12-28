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

/// 内存版链接缓存端口：只记录调用，不读写磁盘。
class _MemoryLinkStore implements MediaLinkStore {
  final Map<String, CachedMediaLink> items = {};
  int putCount = 0;
  int removeCount = 0;

  @override
  CachedMediaLink? get(String key) => items[key];

  @override
  void put(
    String key,
    String url,
    Map<String, String>? headers, {
    int? expiresAt,
  }) {
    putCount++;
    items[key] = CachedMediaLink(
      url: url,
      headers: headers,
      savedAt: DateTime.now(),
      expiresAt: expiresAt,
    );
  }

  @override
  void remove(String key) {
    removeCount++;
    items.remove(key);
  }

  @override
  Future<void> flushNow() async {}
}

/// 代理通过注入的 [MediaLinkStore] 读写链接缓存，不依赖全局单例。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late MediaProxyServer proxy;
  late _MemoryLinkStore store;
  int resolveCount = 0;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_injected_store');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    resolveCount = 0;
    store = _MemoryLinkStore();
    MediaLinkCache.instance = null;

    proxy = (await MediaProxyServer.start())!;
    proxy.linkCache = store;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      resolveCount++;
      return ProxiedSource('http://127.0.0.1:1/t.mp3', null, true);
    };
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const item = Track(
    title: '注入缓存测试',
    trackSources: [
      TrackSource(id: 'injected-store', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('预取取链写入注入的链接缓存，再次预取直接命中不重复取链', () async {
    proxy.registerTrack('injected-key', item: item, quality: '320k');

    await proxy.prefetchAudio('injected-key');
    expect(resolveCount, 1, reason: '首次预取应触发一次取链');
    expect(store.putCount, 1, reason: '取链结果应写入注入的端口');
    expect(store.get('injected-key')?.url, 'http://127.0.0.1:1/t.mp3');
    expect(MediaLinkCache.instance, isNull, reason: '全局单例应保持未初始化，证明代理没有依赖它');

    await proxy.prefetchAudio('injected-key');
    expect(resolveCount, 1, reason: '命中注入缓存后不应再次取链');
  });
}
