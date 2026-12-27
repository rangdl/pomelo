import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/library/data/audio_tag_writer.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/local_archive_service.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/library_task_result.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 记录每次写标签调用的假写入器；[fail] 为 true 时抛异常模拟写标签失败。
class _RecordingTagWriter implements AudioTagWriter {
  final List<({String path, AudioTagMetadata metadata})> calls = [];
  bool fail = false;

  /// 非空时写标签会等它完成，用于把归档挂在「进行中」状态。
  Completer<void>? gate;

  @override
  Future<void> write(String path, AudioTagMetadata metadata) async {
    final g = gate;
    if (g != null) await g.future;
    if (fail) throw StateError('tag write failed');
    calls.add((path: path, metadata: metadata));
  }
}

/// 「边听边存」归档服务：完整缓存 → 写标签 → 复制到本地库 → 入库本地来源。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late Directory archiveDir;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  late LibraryDatabase db;
  late TrackLibraryRepository repo;
  late _RecordingTagWriter tagWriter;

  // 最小合法 MP3 头 + 填充到 minBytes 以上，嗅探为 audio/mpeg。
  final audioBytes = <int>[
    0xFF,
    0xFB,
    0x90,
    0x64,
    ...List<int>.filled(4096, 7),
  ];

  Track track() => Track(
    title: '晴天',
    artists: const ['周杰伦'],
    album: '叶惠美',
    releaseDate: '2003-07-31',
    genre: 'Pop',
    artwork: '',
    trackSources: const [
      TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
    ],
  );

  LocalArchiveService service({
    required bool Function() isEnabled,
    Future<Directory> Function()? resolveDirectory,
  }) => LocalArchiveService(
    repo: repo,
    proxy: proxy,
    isEnabled: isEnabled,
    tagWriter: tagWriter,
    resolveDirectory: resolveDirectory ?? () async => archiveDir,
  );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_archive');
    archiveDir = Directory('${tmp.path}/PomeloMusic');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
    tagWriter = _RecordingTagWriter();

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final range = req.headers.value(HttpHeaders.rangeHeader);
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
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/t.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    proxy.onAudioCached = null;
    proxy.onAudioArchived = null;
    await db.close();
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<File?> cacheFile() async {
    final dir = Directory('${tmp.path}/media_cache/audio');
    if (!await dir.exists()) return null;
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith('.audio')) return e;
    }
    return null;
  }

  test('显式下载与边听边存同曲目并发归档互不复用对方的在途 future', () async {
    final srcDir = Directory('${tmp.path}/src');
    await srcDir.create(recursive: true);
    final dlFile = File('${srcDir.path}/dl.part');
    final autoFile = File('${srcDir.path}/auto.audio');
    await dlFile.writeAsBytes(audioBytes);
    await autoFile.writeAsBytes(audioBytes);

    final svc = service(isEnabled: () => true);
    final events = <ArchiveTaskEvent>[];
    final sub = svc.events.listen(events.add);
    addTearDown(sub.cancel);
    tagWriter.gate = Completer<void>();

    // 显式下载先发起（force + 不推事件），边听边存在其未完成时到达。
    final dlFuture = svc.archive(
      cacheKey: 'k-concurrent',
      cacheId: 'dl-id',
      audioFile: dlFile,
      contentType: 'audio/mpeg',
      track: track(),
      force: true,
      emitEvent: false,
    );
    await Future<void>.delayed(Duration.zero);
    final autoFuture = svc.archive(
      cacheKey: 'k-concurrent',
      cacheId: 'auto-id',
      audioFile: autoFile,
      contentType: 'audio/mpeg',
      track: track(),
    );
    expect(identical(dlFuture, autoFuture), isFalse);

    tagWriter.gate!.complete();
    final results = await Future.wait([dlFuture, autoFuture]);
    expect(results.every((r) => r != null), isTrue);
    await Future<void>.delayed(Duration.zero);
    // 边听边存仍按自己的参数推送事件；显式下载不推。
    expect(events, hasLength(1));
    expect(events.single.path, results[1]!.archivedPath);
  });

  test('归档结果事件：成功发成功事件，异常发失败事件（供结果页汇总）', () async {
    final events = <ArchiveTaskEvent>[];
    final audioFile = File('${tmp.path}/cache.audio');
    await audioFile.writeAsBytes(audioBytes);

    final ok = service(isEnabled: () => true);
    final sub = ok.events.listen(events.add);
    final outcome = await ok.archive(
      cacheKey: 'evt-ok',
      cacheId: 'evt-ok',
      audioFile: audioFile,
      contentType: 'audio/mpeg',
      track: track(),
    );
    expect(outcome, isNotNull);
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(1));
    expect(events.single.succeeded, isTrue);
    expect(events.single.title, '晴天');
    expect(events.single.path, endsWith('晴天 - 周杰伦.mp3'));
    await sub.cancel();

    // 目标目录解析失败 → 归档失败事件带原因。
    final failing = LocalArchiveService(
      repo: repo,
      proxy: proxy,
      isEnabled: () => true,
      tagWriter: tagWriter,
      resolveDirectory: () async => throw StateError('磁盘已满'),
    );
    final failSub = failing.events.listen(events.add);
    final failed = await failing.archive(
      cacheKey: 'evt-fail',
      cacheId: 'evt-fail',
      audioFile: audioFile,
      contentType: 'audio/mpeg',
      track: Track(
        title: '稻香',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(id: 'def', pluginId: 'pm.kugou', sourceKey: 'kg'),
        ],
      ),
    );
    expect(failed, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(2));
    expect(events.last.succeeded, isFalse);
    expect(events.last.title, '稻香');
    // 失败原因走 describeError 归一成短文案（与日志一致）。
    expect(events.last.error, isNotEmpty);
    await failSub.cancel();
  });

  test('开关关闭时不认领：缓存保持原样，不产生归档文件', () async {
    final archive = service(isEnabled: () => false);
    final item = track();
    final url = proxy.registerTrack('k-off', item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    // 等缓存任务落盘。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (await cacheFile() == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await cacheFile(), isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(await archiveDir.exists(), isFalse);
    expect(tagWriter.calls, isEmpty);
  });

  test('归档：复制到本地库、写标签、入库本地来源并删除缓存副本', () async {
    final archive = service(isEnabled: () => true);
    final item = track();
    final cacheKey = 'k-on';
    final url = proxy.registerTrack(cacheKey, item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    // 等归档完成（本地来源入库）。
    Track? loaded;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      final tracks = await db.select(db.tracks).get();
      if (tracks.isNotEmpty) {
        loaded = await repo.loadTrack(tracks.first.id);
        if (loaded?.sourceOfPlugin(kLocalPluginId) != null) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(loaded, isNotNull);
    final local = loaded!.sourceOfPlugin(kLocalPluginId);
    expect(local, isNotNull);
    expect(local!.id, endsWith('晴天 - 周杰伦.mp3'));
    final archived = File(local.id);
    expect(await archived.exists(), isTrue);
    expect(await archived.length(), audioBytes.length);

    // 首选来源与 identity 不变。
    expect(loaded.primarySource!.identity, 'kg:abc');

    // 标签已写，字段来自曲目。
    expect(tagWriter.calls, hasLength(1));
    final meta = tagWriter.calls.single.metadata;
    expect(meta.title, '晴天');
    expect(meta.artist, '周杰伦');
    expect(meta.album, '叶惠美');
    expect(meta.year, 2003);
    expect(meta.genre, 'Pop');

    // 缓存副本最终被删除（等读取结束后）。
    final deadline2 = DateTime.now().add(const Duration(seconds: 5));
    while (await cacheFile() != null && DateTime.now().isBefore(deadline2)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await cacheFile(), isNull, reason: '归档后应删除媒体缓存副本');

    // 原 /stream 地址继续可用，且返回归档文件内容（Range 206）。
    final client2 = HttpClient();
    try {
      final req = await client2.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-3');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);
      final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(body, audioBytes.sublist(0, 4));
    } finally {
      client2.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('重名文件追加序号，不覆盖已有归档', () async {
    await archiveDir.create(recursive: true);
    final existing = File('${archiveDir.path}/晴天 - 周杰伦.mp3');
    await existing.writeAsBytes([1, 2, 3]);

    final archive = service(isEnabled: () => true);
    final item = track();
    final url = proxy.registerTrack('k-dup', item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    Track? loaded;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      final tracks = await db.select(db.tracks).get();
      if (tracks.isNotEmpty) {
        loaded = await repo.loadTrack(tracks.first.id);
        if (loaded?.sourceOfPlugin(kLocalPluginId) != null) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final path = loaded!.sourceOfPlugin(kLocalPluginId)!.id;
    expect(path, endsWith('晴天 - 周杰伦 (1).mp3'));
    expect(await existing.readAsBytes(), [1, 2, 3], reason: '旧文件不能被覆盖');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('写标签失败仍继续归档（宁可丢标签不能丢歌）', () async {
    tagWriter.fail = true;
    final archive = service(isEnabled: () => true);
    final item = track();
    final url = proxy.registerTrack('k-tagfail', item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    Track? loaded;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      final tracks = await db.select(db.tracks).get();
      if (tracks.isNotEmpty) {
        loaded = await repo.loadTrack(tracks.first.id);
        if (loaded?.sourceOfPlugin(kLocalPluginId) != null) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(loaded?.sourceOfPlugin(kLocalPluginId), isNotNull);
    expect(
      File(loaded!.sourceOfPlugin(kLocalPluginId)!.id).existsSync(),
      isTrue,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('归档失败释放认领标记，之后还能重试', () async {
    // 目录指向一个无法创建的位置（把父路径做成普通文件）。
    final blocker = File('${tmp.path}/blocked');
    await blocker.writeAsString('x');
    final archive = service(
      isEnabled: () => true,
      resolveDirectory: () async => Directory('${blocker.path}/sub'),
    );
    final item = track();
    final cacheKey = 'k-fail';
    final url = proxy.registerTrack(cacheKey, item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    // 等缓存落盘且归档尝试失败。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (await cacheFile() == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await cacheFile(), isNotNull, reason: '失败必须保留缓存');
    expect(await db.select(db.tracks).get(), isEmpty);

    // 再请求一次命中缓存：认领标记已释放，应重新尝试归档（这次成功）。
    final archive2 = service(isEnabled: () => true);
    proxy.onAudioCached = archive2.claim;
    final client2 = HttpClient();
    try {
      final res = await (await client2.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client2.close(force: true);
    }

    Track? loaded;
    final deadline2 = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline2)) {
      final tracks = await db.select(db.tracks).get();
      if (tracks.isNotEmpty) {
        loaded = await repo.loadTrack(tracks.first.id);
        if (loaded?.sourceOfPlugin(kLocalPluginId) != null) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(loaded?.sourceOfPlugin(kLocalPluginId), isNotNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('自定义目录优先于默认目录', () async {
    final custom = Directory('${tmp.path}/custom_lib');
    final archive = service(
      isEnabled: () => true,
      resolveDirectory: () async => custom,
    );
    final item = track();
    final url = proxy.registerTrack('k-custom', item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    Track? loaded;
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      final tracks = await db.select(db.tracks).get();
      if (tracks.isNotEmpty) {
        loaded = await repo.loadTrack(tracks.first.id);
        if (loaded?.sourceOfPlugin(kLocalPluginId) != null) break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final path = loaded!.sourceOfPlugin(kLocalPluginId)!.id;
    expect(path, startsWith(custom.path));
    expect(await archiveDir.exists(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('归档回调收到更新后的曲目（带本地来源）', () async {
    final archive = service(isEnabled: () => true);
    final item = track();
    final cacheKey = 'k-callback';
    final url = proxy.registerTrack(cacheKey, item: item, quality: '320k');
    proxy.onAudioCached = archive.claim;

    final completer = Completer<Track>();
    proxy.onAudioArchived = (key, updated) {
      if (key == cacheKey && !completer.isCompleted) {
        completer.complete(updated);
      }
    };

    final client = HttpClient();
    try {
      final res = await (await client.getUrl(Uri.parse(url))).close();
      await res.drain<void>();
    } finally {
      client.close(force: true);
    }

    final updated = await completer.future.timeout(const Duration(seconds: 8));
    expect(updated.sourceOfPlugin(kLocalPluginId), isNotNull);
    expect(updated.primarySource!.identity, 'kg:abc');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('localFileUrl 返回 206 Range，且相同路径复用同一地址', () async {
    final file = File('${tmp.path}/lib.mp3');
    await file.writeAsBytes(audioBytes);
    final url = proxy.localFileUrl(file.path);
    expect(url, isNotNull);
    expect(proxy.localFileUrl(file.path), url);

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url!));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=2-5');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);
      final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(body, audioBytes.sublist(2, 6));
    } finally {
      client.close(force: true);
    }
  });

  test('localFileUrl 对不存在的文件返回 null', () async {
    expect(proxy.localFileUrl('${tmp.path}/missing.mp3'), isNull);
  });
}
