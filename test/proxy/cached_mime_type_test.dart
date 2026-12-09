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

/// 端到端验证：ID3 套壳的 FLAC 缓存，本地命中时必须按 `audio/flac` 下发。
///
/// 线上症状是 `Error decoding audio. position=2s`：缓存其实是 FLAC，代理
/// 却按 `audio/mpeg` 报给播放器。套壳时开头是 `ID3`，真正的 `fLaC` 在标签
/// 之后，必须先 seek 跳过标签才能认出来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  /// ID3v2 头 + 指定大小的标签体 + 真正的音频数据。
  List<int> id3Wrapped(List<int> body, {int tagBodySize = 4096}) {
    final synchsafe = [
      (tagBodySize >> 21) & 0x7F,
      (tagBodySize >> 14) & 0x7F,
      (tagBodySize >> 7) & 0x7F,
      tagBodySize & 0x7F,
    ];
    return [
      0x49, 0x44, 0x33, 0x03, 0x00, 0x00, // "ID3" v2.3 flags
      ...synchsafe,
      ...List<int>.filled(tagBodySize, 0),
      ...body,
    ];
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_mime');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    proxy = (await MediaProxyServer.start())!;
  });

  tearDown(() async {
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const item = Track(
    id: 'song-flac',
    title: 'song-flac',
    trackSources: [
      TrackSource(id: 'song-flac', raw: {'_pluginId': 'p1'}),
    ],
  );

  /// 让上游返回指定字节与 Content-Type。
  void serve(List<int> bytes, String contentType) {
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType.parse(contentType);
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentLength = bytes.length;
      res.add(bytes);
      await res.close();
    });
  }

  /// 触发一次完整下载，把文件落到缓存里。
  Future<void> warmCache() async {
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource('http://127.0.0.1:${upstream.port}/t', null, true);
    };
    final url = proxy.registerTrack('kflac', item: item, quality: 'high');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }
  }

  /// 模拟「进程重启」：新建代理，内存里的 entry 全没了，只能靠磁盘。
  Future<MediaProxyServer> restartProxy() async {
    final fresh = (await MediaProxyServer.start())!;
    fresh.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource('http://127.0.0.1:${upstream.port}/t', null, true);
    };
    return fresh;
  }

  test('ID3 套壳 FLAC：重启后本地命中按 audio/flac 下发', () async {
    // 足够长、且开头是合法 FLAC 标识的「音频」。
    final flacBody = [
      0x66,
      0x4C,
      0x61,
      0x43,
      ...List<int>.filled(64 * 1024, 7),
    ];
    serve(id3Wrapped(flacBody), 'audio/x-flac');
    await warmCache();

    final restarted = await restartProxy();
    final url = restarted.registerTrack('kflac', item: item, quality: 'high');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      await res.drain<void>();

      expect(
        res.headers.contentType?.mimeType,
        'audio/flac',
        reason: '以文件实际内容为准，不该照抄上游的非标准写法',
      );
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('上游把 FLAC 谎报成 audio/mpeg 时，仍按文件内容判为 audio/flac', () async {
    final flacBody = [
      0x66,
      0x4C,
      0x61,
      0x43,
      ...List<int>.filled(64 * 1024, 7),
    ];
    // 关键：响应头撒谎。
    serve(id3Wrapped(flacBody), 'audio/mpeg');
    await warmCache();

    final restarted = await restartProxy();
    final url = restarted.registerTrack('kflac', item: item, quality: 'high');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(
        res.headers.contentType?.mimeType,
        'audio/flac',
        reason: '上游 Content-Type 不可信，必须以缓存文件实际格式为准',
      );
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('普通 MP3：重启后仍按 audio/mpeg 下发', () async {
    final mp3Body = [0xFF, 0xFB, ...List<int>.filled(64 * 1024, 7)];
    serve(mp3Body, 'audio/mpeg');
    await warmCache();

    final restarted = await restartProxy();
    final url = restarted.registerTrack('kflac', item: item, quality: 'high');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(res.headers.contentType?.mimeType, 'audio/mpeg');
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
