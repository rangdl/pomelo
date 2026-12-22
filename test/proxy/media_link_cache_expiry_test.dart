import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_link_cache.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late MediaLinkCache cache;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_link_cache_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    cache = await MediaLinkCache.open();
  });

  tearDown(() async {
    await cache.clear();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('expiresAt 未到：命中返回链接', () {
    final future = DateTime.now()
        .add(const Duration(hours: 1))
        .millisecondsSinceEpoch;
    cache.put('k1', 'http://example.com/a.mp3', {
      'Referer': 'x',
    }, expiresAt: future);
    final hit = cache.get('k1');
    expect(hit, isNotNull);
    expect(hit!.url, 'http://example.com/a.mp3');
    expect(hit.headers, {'Referer': 'x'});
    expect(hit.expiresAt, future);
  });

  test('expiresAt 已过：命中即淘汰并返回 null', () {
    final past = DateTime.now()
        .subtract(const Duration(seconds: 1))
        .millisecondsSinceEpoch;
    cache.put('k2', 'http://example.com/b.mp3', null, expiresAt: past);
    expect(cache.get('k2'), isNull);
    expect(cache.count, 0, reason: '过期条目应被移除');
  });

  test('不设 expiresAt：永不过期（沿用「请求失败再淘汰」策略）', () {
    cache.put('k3', 'http://example.com/c.mp3', null);
    expect(cache.get('k3'), isNotNull);
  });
}
