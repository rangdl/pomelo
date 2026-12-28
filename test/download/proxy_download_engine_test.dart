import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/download/data/proxy_download_engine.dart';
import 'package:pomelo/features/download/domain/download_task.dart';
import 'package:pomelo/features/library/data/audio_tag_writer.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/local_archive_service.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _NoopTagWriter implements AudioTagWriter {
  const _NoopTagWriter();

  @override
  Future<void> write(String path, AudioTagMetadata metadata) async {}
}

/// 下载执行器集成：代理取链 → 现有归档逻辑入库 → 删除（移出库 + 可选删文件）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late Directory archiveDir;
  late Directory downloadDir;
  late HttpServer upstream;
  late MediaProxyServer proxy;
  late LibraryDatabase db;
  late TrackLibraryRepository repo;
  late ProxyDownloadEngine engine;

  final audioBytes = <int>[
    0xFF,
    0xFB,
    0x90,
    0x64,
    ...List<int>.filled(4096, 7),
  ];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_download_engine');
    archiveDir = Directory('${tmp.path}/PomeloMusic');
    downloadDir = Directory('${tmp.path}/downloads');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    MediaLinkCache.instance = null;
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);

    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.add(audioBytes);
      await res.close();
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async =>
        ProxiedSource('http://127.0.0.1:${upstream.port}/t.mp3', null, true);

    final archive = LocalArchiveService(
      repo: repo,
      proxy: proxy,
      isEnabled: () => false,
      tagWriter: const _NoopTagWriter(),
      resolveDirectory: () async => archiveDir,
    );
    engine = ProxyDownloadEngine(
      proxy: proxy,
      archive: archive,
      resolveRepo: () async => repo,
      resolveDirectory: () async => downloadDir,
    );
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    await db.close();
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('下载完成走归档入库（开关关闭也强制归档），临时文件清理', () async {
    const track = Track(
      title: '晴天',
      artists: ['周杰伦'],
      album: '叶惠美',
      trackSources: [
        TrackSource(id: 'dl-1', pluginId: 'pm.demo', sourceKey: 'kg'),
      ],
    );
    final progress = <int>[];
    final artifact = await engine.download(
      cacheKey: 'k-engine',
      cacheId: downloadCacheIdOf('k-engine'),
      track: track,
      quality: AudioQuality.high,
      onProgress: (received, _) => progress.add(received),
      isCancelled: () => false,
    );
    expect(progress.last, audioBytes.length);
    expect(artifact.sizeBytes, audioBytes.length);
    expect(await File(artifact.filePath).exists(), isTrue);
    expect(artifact.filePath, endsWith('晴天 - 周杰伦.mp3'));
    // 临时下载文件已清理。
    final parts = await downloadDir
        .list()
        .where((e) => e.path.endsWith('.part'))
        .toList();
    expect(parts, isEmpty);

    // 已入库为本地曲目，且带本地来源。
    final localTracks = await repo.loadLocalTracks();
    expect(localTracks, hasLength(1));
    expect(localTracks.single.title, '晴天');
    expect(
      localTracks.single.sourceOfPlugin(kLocalPluginId)?.id,
      artifact.filePath,
    );
    expect(artifact.trackId, isNotNull);

    // 删除：移出本地来源（曲目仍有在线来源，保留曲目行），再删文件。
    final removedTrack = await engine.removeLocalSource(
      artifact.trackId!,
      filePath: artifact.filePath,
    );
    expect(removedTrack, isFalse);
    expect(await repo.loadLocalTracks(), isEmpty);
    await engine.deleteFile(artifact.filePath);
    expect(await File(artifact.filePath).exists(), isFalse);
  });
}
