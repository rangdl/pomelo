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

/// 冷启动续播失败的回归。
///
/// 真实日志（v0.4.3 采集）：
/// ```
/// 15:05:44.981 proxy 上游已响应 status=416 contentLength=190 mime=text/html
///                         resumeFrom=25128028
/// 15:05:44.998 proxy 音频请求处理结束 status=416
/// 15:05:47.999 playback 播放失败 Failed to open http://127.0.0.1:62191/...
/// ```
///
/// 上次播这首 flac（25MB）时边播边存留下 `.downloading` 残片；应用被杀掉
/// 重启，残片还在。重启后点播放，代理拿残片长度当续传偏移发给上游，上游
/// 认为超出文件范围回 416。代理当时把这段 `text/html` 错误页原样转给
/// 播放器，mpv 解不开就报 `Failed to open`。
///
/// 现在的要求：416 必须被识别为「残片无效」，丢掉残片后从头重下，
/// 而不是把错误页转给播放器。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(64 * 1024, (i) => i % 251);
  final seenRanges = <String?>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_416');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    seenRanges.clear();

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      seenRanges.add(range);
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

      // 关键：偏移一旦 >= 文件长度，就像真实 CDN 那样回 416 错误页。
      if (range != null && range.startsWith('bytes=')) {
        final start = int.tryParse(range.substring(6).split('-').first) ?? 0;
        if (start >= audioBytes.length) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.contentType = ContentType('text', 'html');
          res.write(
            '<html><body>416 Requested Range Not Satisfiable</body></html>',
          );
          await res.close();
          return;
        }
        final slice = audioBytes.sublist(start);
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${audioBytes.length - 1}/${audioBytes.length}',
        );
        res.contentLength = slice.length;
        res.add(slice);
        await res.close();
        return;
      }

      res.contentLength = audioBytes.length;
      res.add(audioBytes);
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async =>
        ProxiedSource('http://127.0.0.1:${upstream.port}/t.flac', null, true);
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// 直接在磁盘上放一个「比上游还长」的残片，模拟上次中断留下的坏续传点。
  Future<void> plantOversizedPart(String cacheKey) async {
    final cacheId = _md5OfAudioKey(cacheKey);
    final audioDir = Directory('${tmp.path}/media_cache/audio');
    await audioDir.create(recursive: true);
    final part = File('${audioDir.path}/$cacheId.audio.downloading');
    // 比真实文件长，续传偏移必然超出上游范围。
    await part.writeAsBytes(List<int>.filled(audioBytes.length + 4096, 7));
    // meta 与本次远端地址一致，确保走的是「同源续传」而不是「直接丢弃」。
    await File('${part.path}.meta')
        .writeAsString('http://127.0.0.1:${upstream.port}/t.flac', flush: true);
  }

  test('残片偏移超出上游范围（416）时，丢弃残片从头重下，不把错误页转给播放器', () async {
    const item = Track(
      id: 'k416',
      title: '续播',
      trackSources: [
        TrackSource(id: 'k416', raw: {'_pluginId': 'p1'}),
      ],
    );
    const cacheKey = 'p1:k416:歌手:high';
    final url = proxy.registerTrack(cacheKey, item: item, quality: 'high');
    await plantOversizedPart(cacheKey);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      // 播放器从头拉整段，代理会先试本地残片续传。
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      final body = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );

      expect(
        res.statusCode,
        HttpStatus.ok,
        reason: '重下成功后应回 200，而不是把上游的 416 转给播放器',
      );
      expect(
        res.headers.contentType?.mimeType,
        'audio/mpeg',
        reason: '不能把 text/html 错误页当成音频回给 mpv（正是它报 Failed to open 的原因）',
      );
      expect(body.length, audioBytes.length, reason: '应完整拿到上游内容');

      // 第一次带残片偏移被 416，第二次必须去掉 Range 从头请求。
      expect(seenRanges.length, greaterThanOrEqualTo(2));
      expect(
        seenRanges.first,
        'bytes=${audioBytes.length + 4096}-',
        reason: '第一次应尝试续传（这正是触发 416 的请求）',
      );
      expect(seenRanges.last, isNull, reason: '重试必须不再带 Range');
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('没有残片时行为不变：一次请求、200、完整内容', () async {
    const item = Track(
      id: 'fresh',
      title: '正常',
      trackSources: [
        TrackSource(id: 'fresh', raw: {'_pluginId': 'p1'}),
      ],
    );
    final url = proxy.registerTrack(
      'p1:fresh:歌手:high',
      item: item,
      quality: 'high',
    );

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      final body = await res.fold<int>(0, (n, c) => n + c.length);
      expect(res.statusCode, HttpStatus.ok);
      expect(body, audioBytes.length);
      expect(seenRanges.length, 1, reason: '无残片时不该有额外重试');
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// 复刻代理内部的缓存文件名规则（`md5('audio:<cacheKey>')`）。
String _md5OfAudioKey(String cacheKey) =>
    md5.convert(utf8.encode('audio:$cacheKey')).toString();
