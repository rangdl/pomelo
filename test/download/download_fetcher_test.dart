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

/// 代理显式下载：复用取链、支持 Range 续传与取消。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  int resolveCount = 0;
  String? lastRange;
  final audioBytes = <int>[
    0xFF,
    0xFB,
    0x90,
    0x64,
    ...List<int>.generate(4096, (i) => i % 256),
  ];

  const track = Track(
    title: '下载测试',
    artists: ['歌手'],
    trackSources: [
      TrackSource(id: 'dl-1', pluginId: 'pm.demo', sourceKey: 'kg'),
    ],
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_download_fetch');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    MediaLinkCache.instance = null;
    resolveCount = 0;
    lastRange = null;

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final range = req.headers.value(HttpHeaders.rangeHeader);
      lastRange = range;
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
      res.add(slice);
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      resolveCount++;
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/t.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('复用代理取链完整下载并上报进度', () async {
    final partFile = File('${tmp.path}/dl/full.part');
    final progress = <({int received, int? total})>[];
    final result = await proxy.downloadAudioToFile(
      cacheKey: 'k-full',
      item: track,
      quality: 'high',
      partFile: partFile,
      onProgress: (received, total) =>
          progress.add((received: received, total: total)),
      isCancelled: () => false,
    );
    expect(resolveCount, 1, reason: '必须经代理的 trackResolver 取链');
    expect(result.bytes, audioBytes.length);
    expect(await partFile.length(), audioBytes.length);
    expect(await partFile.readAsBytes(), audioBytes);
    expect(progress.last.received, audioBytes.length);
    expect(progress.last.total, audioBytes.length);
  });

  test('已有残片时用 Range 续传，只拉取剩余字节', () async {
    final partFile = File('${tmp.path}/dl/resume.part');
    await partFile.parent.create(recursive: true);
    await partFile.writeAsBytes(audioBytes.sublist(0, 1500));
    final progress = <int>[];
    final result = await proxy.downloadAudioToFile(
      cacheKey: 'k-resume',
      item: track,
      quality: 'high',
      partFile: partFile,
      onProgress: (received, _) => progress.add(received),
      isCancelled: () => false,
    );
    expect(lastRange, 'bytes=1500-');
    expect(progress.first, 1500);
    expect(result.bytes, audioBytes.length);
    expect(await partFile.readAsBytes(), audioBytes);
  });

  test('取消时抛出 DownloadFetchCancelled 且不落盘', () async {
    final partFile = File('${tmp.path}/dl/cancel.part');
    await expectLater(
      proxy.downloadAudioToFile(
        cacheKey: 'k-cancel',
        item: track,
        quality: 'high',
        partFile: partFile,
        onProgress: (_, _) {},
        isCancelled: () => true,
      ),
      throwsA(isA<DownloadFetchCancelled>()),
    );
    expect(await partFile.exists(), isFalse);
  });

  test('取链失败时抛出可读异常', () async {
    proxy.trackResolver = (item, quality, {required onProgress}) async => null;
    final partFile = File('${tmp.path}/dl/fail.part');
    await expectLater(
      proxy.downloadAudioToFile(
        cacheKey: 'k-fail',
        item: track,
        quality: 'high',
        partFile: partFile,
        onProgress: (_, _) {},
        isCancelled: () => false,
      ),
      throwsA(
        isA<DownloadFetchException>().having(
          (e) => e.message,
          'message',
          contains('下载链接'),
        ),
      ),
    );
  });
}
