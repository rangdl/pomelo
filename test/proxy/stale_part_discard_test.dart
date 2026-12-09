import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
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

/// 未下载完成的残片不能被续用，下次播放必须从头覆盖。
///
/// 续传要靠「残片末尾之后接着拼」保证字节连续，但这里同时存在多路并发请求
/// （播放器并发发 Range、prefetchAudio 预热、切歌时旧连接未断），任何一路判断
/// 失误都会拼出「长度正确但内容错位」的文件——它能通过大小检查、能通过格式
/// 嗅探，却播两秒就 `Error decoding audio`，排查成本极高。
/// 现在改为：见到旧残片一律丢弃，从头写。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  /// 上游真实内容。
  final audioBytes = List<int>.generate(200 * 1024, (i) => i % 256);

  /// 上次中断留下的坏残片（内容与上游完全不同）。
  final staleBytes = List<int>.generate(80 * 1024, (i) => 255 - (i % 256));

  /// 上游每次收到的 Range 头（null 表示没有 Range）。
  final upstreamRanges = <String?>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_stale');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstreamRanges.clear();
    upstream.listen((req) async {
      final res = req.response;
      // 记录上游收到的 Range：若代理拿旧残片续传，这里会看到 bytes=<非0>-
      upstreamRanges.add(req.headers.value(HttpHeaders.rangeHeader));
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentLength = audioBytes.length;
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

  const item = Track(
    id: 'song-stale',
    title: 'song-stale',
    trackSources: [
      TrackSource(id: 'song-stale', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('存在旧残片时，从头下载并覆盖，不拼接到残片后面', () async {
    final url = proxy.registerTrack('kstale', item: item, quality: 'high');

    // 直接预置一份「上次中断」的坏残片：内容与上游完全不同，长度 80KB。
    // 缓存布局：<appSupport>/media_cache/audio/<md5('audio:<cacheKey>)>.audio.downloading
    final cacheId = md5.convert(utf8.encode('audio:kstale')).toString();
    final partFile = File(
      '${tmp.path}/media_cache/audio/$cacheId.audio.downloading',
    );
    await partFile.parent.create(recursive: true);
    await partFile.writeAsBytes(staleBytes, flush: true);
    expect(await partFile.exists(), isTrue, reason: '残片应已写入');

    // 请求播放：必须从头下载，不接在残片后面。
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      final body = <int>[];
      await for (final chunk in res) {
        body.addAll(chunk);
      }

      expect(body.length, audioBytes.length, reason: '重下必须是完整长度，不能接在旧残片后面');
      expect(body, audioBytes, reason: '内容必须与上游一致；拼接过残片会出现长度对但内容错位的坏文件');

      // 关键断言：不能向上游发 `bytes=<非0>-` 的续传请求。
      // 旧实现会按残片长度 resumeFrom=80KB 去续传，把残片和后续内容拼在一起。
      final resumeRequests = upstreamRanges.where(
        (r) => r != null && r != 'bytes=0-',
      );
      expect(
        resumeRequests,
        isEmpty,
        reason: '存在旧残片时不应发起续传请求，实际收到：$upstreamRanges',
      );
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
