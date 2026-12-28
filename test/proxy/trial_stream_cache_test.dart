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

/// 上游正常回 200 但只给 30 秒试听片段：体积远小于「声明时长的合理大小」，
/// 不能进入持久缓存（否则下次播放直接命中残片）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  var requests = 0;

  // 300KB 的「音频」，对应声明时长 4 分钟的曲目。
  final trialBytes = List<int>.generate(300 * 1024, (i) => i % 256);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_trial');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    requests = 0;

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      requests++;
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentLength = trialBytes.length;
      res.add(trialBytes);
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/trial.mp3',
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
    title: '试听片段',
    duration: Duration(minutes: 4),
    trackSources: [
      TrackSource(id: 'trial-song', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('疑似试听片段不写入持久缓存，下次仍会回源', () async {
    final url = proxy.registerTrack('ktrial', item: item, quality: '320k');

    Future<int> fetch() async {
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close();
        final n = await res.fold<int>(0, (n, c) => n + c.length);
        return n;
      } finally {
        client.close(force: true);
      }
    }

    final first = await fetch();
    expect(first, trialBytes.length);

    // 等缓存任务收尾（试听片段不归档，`.part` 会被清理、任务从单飞表移除），
    // 再发第二次请求；固定等待在并行测试负载高时会早于收尾完成，第二次请求
    // 会复用未结束的任务读到 `.part`，看起来像「命中缓存」。
    final audioDir = Directory('${tmp.path}/media_cache/audio');
    bool hasPart() =>
        audioDir.existsSync() &&
        audioDir.listSync().whereType<File>().any(
          (f) => f.path.endsWith('.part'),
        );
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline) && hasPart()) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // 任务在删除 `.part` 后紧接着从单飞表移除，让出一个事件循环周期。
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 不应落盘为正式缓存：再次请求应重新向上游拉取。
    final before = requests;
    final second = await fetch();
    expect(second, trialBytes.length);
    expect(requests, greaterThan(before), reason: '试听片段不应命中本地缓存');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('正常长度的完整音频仍会归档缓存', () async {
    // 直接改主代理的 resolver 指向一个大文件上游：≥ 520KB 且时长为 4 分钟，
    // 不会被判成试听片段。这里只断言「缓存文件已归档」，不重复发第二次
    // 请求——同一 HttpClient 连接池在短连接下复用会掩盖真实播放路径。
    final fullBytes = List<int>.generate(700 * 1024, (i) => i % 256);
    final fullUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => fullUpstream.close(force: true));
    fullUpstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.contentLength = fullBytes.length;
      res.add(fullBytes);
      await res.close();
    });

    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${fullUpstream.port}/full.mp3',
        null,
        true,
      );
    };
    final url = proxy.registerTrack('kfull', item: item, quality: '320k');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      final n = await res.fold<int>(0, (a, c) => a + c.length);
      expect(n, fullBytes.length);
    } finally {
      client.close(force: true);
    }

    // 等归档落定，检查磁盘上确实有一份正式缓存文件。
    // 客户端按 Content-Length 读满即结束响应，服务端 rename 在响应 EOF 后
    // 几毫秒才落定；固定等待在并行负载高时会早于归档，因此轮询等待。
    final audioDir = Directory('${tmp.path}/media_cache/audio');
    List<File> findCached() => audioDir.existsSync()
        ? audioDir
              .listSync()
              .whereType<File>()
              .where((f) => f.path.endsWith('.audio'))
              .toList()
        : <File>[];
    var files = <File>[];
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline)) {
      files = findCached();
      if (files.isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(files, isNotEmpty, reason: '完整音频应归档为正式缓存');
    expect(files.single.lengthSync(), fullBytes.length);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
