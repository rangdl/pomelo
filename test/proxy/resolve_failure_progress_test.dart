import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/features/plugins/runtime/plugin_call_exception.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late MediaProxyServer proxy;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_resolve');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    proxy = (await MediaProxyServer.start())!;
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const item = Track(
    title: 'resolve-fail',
    trackSources: [
      TrackSource(id: 'resolve-fail', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('播放器实际请求的流取链失败时，进度带上原始可见错误与 auto 标记', () async {
    final progress = <MediaResolveProgress>[];
    proxy.onResolveProgress = (key, p) => progress.add(p);
    final error = PluginCallException('请先登录', code: 'AUTH_REQUIRED');
    var calls = 0;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      calls++;
      throw error;
    };

    final url = proxy.registerTrack(
      'kfail',
      item: item,
      quality: '320k',
      auto: true,
    );
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.notFound);
    } finally {
      client.close(force: true);
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final failures = progress.whereType<ResolveFailedProgress>().toList();
    expect(failures, isNotEmpty);
    expect(calls, 1, reason: '取链失败不应被重复调用');
    expect(failures.first.error, same(error));
    expect(failures.first.auto, isTrue);
  });

  test('预取阶段取链失败不上报 ResolveFailedProgress，不触发失败处理', () async {
    final progress = <MediaResolveProgress>[];
    proxy.onResolveProgress = (key, p) => progress.add(p);
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      throw PluginCallException('请先登录', code: 'AUTH_REQUIRED');
    };

    proxy.registerTrack('kpre', item: item, quality: '320k');
    await proxy.prefetchAudio('kpre');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(
      progress.whereType<ResolveFailedProgress>(),
      isEmpty,
      reason: '预取失败不得触发失败提示或停播',
    );
  });
}
