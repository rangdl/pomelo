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

/// 客户端带非零 Range（拖动 seek）时：代理应原样透传该 Range 给上游、
/// 把上游的 206 原样回给客户端，且**不**做本地残片续传拼接（避免内容错位）
/// 与落盘缓存污染。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 的 binding 会把 HttpClient 替换成「一律返回 400」的假实现，
  // 这里要打真实的本地上游 HttpServer，必须恢复真实 HttpClient。
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  String? upstreamRangeSeen;

  final audioBytes = List<int>.generate(100 * 1024, (i) => i % 256);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_range');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      upstreamRangeSeen = range;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (range != null) {
        // 模拟只返回指定区间（简化：从 0 给出 206）。
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${audioBytes.length - 1}/${audioBytes.length}',
        );
      }
      res.add(audioBytes);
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

  test('非零 Range 被原样透传，响应 206，不拼接本地残片', () async {
    const item = Track(
      id: 'song-r',
      title: 'song-r',
      trackSources: [
        TrackSource(id: 'song-r', raw: {'_pluginId': 'p1'}),
      ],
    );
    final url = proxy.registerTrack('kr', item: item, quality: '320k');

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-');
      final res = await req.close();
      final body = await res.fold<int>(0, (n, chunk) => n + chunk.length);

      expect(upstreamRangeSeen, 'bytes=1000-', reason: 'Range 应原样透传上游');
      expect(res.statusCode, HttpStatus.partialContent);
      // 透传时 body 就是上游给的内容（这里上游回全量，代理不再额外拼前缀）。
      expect(body, audioBytes.length);
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('插件用小写 user-agent 时，UA 仍会透传给上游', () async {
    String? seenUa;
    final uaUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    uaUpstream.listen((req) async {
      seenUa = req.headers.value(HttpHeaders.userAgentHeader);
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.add(audioBytes);
      await res.close();
    });
    addTearDown(() => uaUpstream.close(force: true));

    const item = Track(
      id: 'song-ua',
      title: 'song-ua',
      trackSources: [
        TrackSource(id: 'song-ua', raw: {'_pluginId': 'p1'}),
      ],
    );
    final proxy2 = (await MediaProxyServer.start())!;
    proxy2.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${uaUpstream.port}/u.mp3',
        // MusicFree 插件常写成小写；必须被识别为 UA 而不是普通头。
        {'user-agent': 'pomelo-test-agent'},
        false,
      );
    };

    final url = proxy2.registerTrack('kua', item: item, quality: '320k');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(seenUa, 'pomelo-test-agent');
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
