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

/// 播放器会并发发多个请求：一条 `bytes=0-` 整段拉（写盘），
/// 同时几条 `bytes=<尾部>-` 去读元数据（只透传）。
///
/// 曾经「丢弃旧残片」写在抢写盘独占之前，区间请求也会去删 `.downloading`，
/// 把正在写的那一路的文件删掉，对方收尾 rename 时报
/// `PathNotFoundException: Cannot rename ... .downloading (No such file)`，
/// 缓存因此永远建不起来。线上日志（v0.9.3）就是这个现象。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(200 * 1024, (i) => i % 256);
  final servedRanges = <String?>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_mixed');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    servedRanges.clear();

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      servedRanges.add(range);
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      var start = 0;
      if (range != null) {
        final m = RegExp(r'bytes=(\d+)-').firstMatch(range);
        if (m != null) start = int.parse(m.group(1)!);
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${audioBytes.length - 1}/${audioBytes.length}',
        );
      }
      final slice = audioBytes.sublist(start);
      res.contentLength = slice.length;
      // 慢一点吐，让整段拉的那条请求还在写盘时，区间请求已经进来。
      res.add(slice.sublist(0, slice.length ~/ 2));
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      res.add(slice.sublist(slice.length ~/ 2));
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
    title: 'song-mixed',
    trackSources: [
      TrackSource(id: 'song-mixed', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('整段拉与尾部 Range 并发时，缓存仍能正常归档', () async {
    final url = proxy.registerTrack('kmixed', item: item, quality: 'high');
    final client = HttpClient();

    try {
      // 先发整段拉（这条会写盘），不等它结束。
      final fullFuture = () async {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final res = await req.close();
        return res.fold<int>(0, (n, c) => n + c.length);
      }();

      // 紧接着发几条尾部 Range（模拟 mpv 找 FLAC 元数据）。
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final tailFutures = <Future<int>>[];
      for (final start in [199000, 198000, 197000]) {
        tailFutures.add(() async {
          final req = await client.getUrl(Uri.parse(url));
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-');
          final res = await req.close();
          return res.fold<int>(0, (n, c) => n + c.length);
        }());
      }

      final fullLen = await fullFuture;
      await Future.wait(tailFutures);

      expect(fullLen, audioBytes.length, reason: '整段拉应拿到完整内容');

      // 关键：缓存文件必须真的落盘，而不是因为并发删除导致 rename 失败。
      //
      // 客户端按 Content-Length 读满字节即结束响应，服务端此时可能仍在等
      // 读租约释放后做 rename（归档在响应 EOF 之后几毫秒落定），因此轮询
      // 等待归档完成，而不是立刻断言。
      final audioDir = Directory('${tmp.path}/media_cache/audio');
      Future<List<File>> findCached() async {
        final files = <File>[];
        if (await audioDir.exists()) {
          await for (final e in audioDir.list()) {
            if (e is File && e.path.endsWith('.audio')) files.add(e);
          }
        }
        return files;
      }

      var cached = <File>[];
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        cached = await findCached();
        if (cached.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(cached, hasLength(1), reason: '并发请求不应把正在写的残片删掉，缓存必须成功归档');
      expect(
        await cached.single.length(),
        audioBytes.length,
        reason: '归档的缓存内容应完整',
      );
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
