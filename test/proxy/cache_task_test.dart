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

/// 独立缓存任务：缓存不依附于播放器那条 HTTP 请求。
///
/// - 播放器中途断开（切歌 / 拖动）只是停止本次读取，任务继续把整首下完并归档；
/// - seek 的非零 Range 在 `.part` 还没下到目标位置时，从任务等缓存追上再返回，
///   而不是重新向上游拉一遍。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(200 * 1024, (i) => i % 256);
  final upstreamRanges = <String?>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_task');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    upstreamRanges.clear();

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      upstreamRanges.add(range);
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
      // 分段慢吐，让客户端有机会在下载中途断开 / 发 Range。
      final half = slice.length ~/ 2;
      res.add(slice.sublist(0, half));
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      res.add(slice.sublist(half));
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
    title: 'task-song',
    trackSources: [
      TrackSource(id: 'task-song', raw: {'_pluginId': 'p1'}),
    ],
  );

  Future<File?> cachedAudioFile() async {
    final audioDir = Directory('${tmp.path}/media_cache/audio');
    if (!await audioDir.exists()) return null;
    await for (final e in audioDir.list()) {
      if (e is File && e.path.endsWith('.audio')) return e;
    }
    return null;
  }

  test('客户端中途断开后，缓存任务继续下载并完成归档', () async {
    final url = proxy.registerTrack('ktask', item: item, quality: '320k');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      // 只读一小段就断开，模拟切歌 / 拖动离开。
      final sub = res.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await sub.cancel();
    } finally {
      client.close(force: true);
    }

    // 等任务在后台收完并归档。
    var cached = await cachedAudioFile();
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (cached == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      cached = await cachedAudioFile();
    }
    expect(cached, isNotNull, reason: '客户端断开不应取消独立缓存任务');
    expect(await cached!.length(), audioBytes.length);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('seek 到尚未缓存的位置：等缓存追上后返回 206，不重新拉上游', () async {
    final url = proxy.registerTrack('kseek', item: item, quality: '320k');
    final client = HttpClient();
    try {
      // 先发整段请求让任务启动（读一会儿就断开，任务继续下）。
      final fullReq = await client.getUrl(Uri.parse(url));
      final fullRes = await fullReq.close();
      final sub = fullRes.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 40));

      // 立刻 seek 到后半段（此时 .part 还没下到）。
      final rangeReq = await client.getUrl(Uri.parse(url));
      rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=150000-');
      final rangeRes = await rangeReq.close();
      final body = await rangeRes.fold<List<int>>(
        <int>[],
        (acc, c) => acc..addAll(c),
      );

      expect(rangeRes.statusCode, HttpStatus.partialContent);
      expect(
        rangeRes.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 150000-${audioBytes.length - 1}/${audioBytes.length}',
      );
      expect(body, audioBytes.sublist(150000), reason: 'Range 内容必须与上游一致');
      // 除首个整段请求外，不应再出现非零 Range 的上游请求。
      final nonZero = upstreamRanges.where((r) => r != null && r != 'bytes=0-');
      expect(nonZero, isEmpty, reason: '已缓存的区间应直接读 .part，实际：$upstreamRanges');

      await sub.cancel();
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Range 起点超出文件长度时返回 416', () async {
    final url = proxy.registerTrack('k416b', item: item, quality: '320k');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=${audioBytes.length + 100}-',
      );
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      expect(
        res.headers.value(HttpHeaders.contentRangeHeader),
        'bytes */${audioBytes.length}',
      );
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
