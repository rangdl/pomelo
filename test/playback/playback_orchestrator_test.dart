import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/application/playback_orchestrator.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/playback/data/media_link_cache.dart';
import 'package:pomelo/features/playback/domain/playback_completed.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/domain/playback_ports.dart';
import 'package:pomelo/features/playback/domain/playback_target.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/features/plugins/presentation/plugin_providers.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/network/network_status.dart';

/// 固定在线状态的网络 provider，避免单测触碰平台通道。
class _AlwaysOnline extends NetworkStatusNotifier {
  @override
  NetworkStatus build() => NetworkStatus.onlineStatus;
}

/// 固定前台的播放前后台状态，避免单测触碰 WidgetsBinding。
class _AlwaysForeground extends PlaybackForegroundNotifier {
  @override
  bool build() => true;
}

/// 假播放宿主：记录 open/play/pause/stop/seek，提供可注入的已加载状态。
class _FakeHost implements PlaybackHost {
  final List<String> calls = [];
  final List<String> openedUrls = [];
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final completedCtrl = StreamController<PlaybackCompleted>.broadcast();
  final advancedCtrl = StreamController<void>.broadcast();

  @override
  String? loadedId;
  @override
  bool hasLoaded(String? id) => id != null && id == loadedId;
  @override
  bool userPaused = false;
  @override
  bool playing = false;
  @override
  bool buffering = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;

  Duration? resumeAt;
  Duration? lastSeek;
  int lastQueueIndex = -1;
  Map<String, String>? lastHeaders;
  Duration? lastStart;
  Duration? lastEnd;
  MediaMeta? lastMeta;
  bool waitReadyResult = true;
  bool clearResumeCalled = false;
  bool expectSeekCalled = false;

  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<PlaybackCompleted> get playbackCompletedStream => completedCtrl.stream;
  @override
  Stream<void> get advancedStream => advancedCtrl.stream;

  @override
  Duration? resumePositionFor(String id) => id == loadedId ? resumeAt : null;
  @override
  void clearResumeState() => clearResumeCalled = true;
  @override
  void expectSeekTo(Duration target) => expectSeekCalled = true;
  @override
  void clearSeekExpectation() {}
  @override
  Future<bool> waitUntilReady({
    Duration timeout = const Duration(seconds: 8),
  }) async => waitReadyResult;
  @override
  void updateQueueIndex(int index) => lastQueueIndex = index;

  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) async {
    calls.add('open');
    openedUrls.add(url);
    loadedId = meta?.id;
    lastHeaders = headers;
    lastMeta = meta;
    lastStart = start;
    lastEnd = end;
  }

  @override
  Future<void> play() async {
    calls.add('play');
    playing = true;
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    playing = false;
    userPaused = true;
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    loadedId = null;
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add('seek');
    lastSeek = position;
  }

  @override
  Future<void> setVolume(double volume) async => calls.add('setVolume');

  Future<void> close() async {
    await positionCtrl.close();
    await durationCtrl.close();
    await playingCtrl.close();
    await bufferingCtrl.close();
    await completedCtrl.close();
    await advancedCtrl.close();
  }
}

/// 内存版链接缓存端口：验证编排层只通过注入端口读写缓存。
class _MemoryLinkStore implements MediaLinkStore {
  final Map<String, CachedMediaLink> items = {};
  int removeCount = 0;

  @override
  CachedMediaLink? get(String key) => items[key];

  @override
  void put(
    String key,
    String url,
    Map<String, String>? headers, {
    int? expiresAt,
  }) {
    items[key] = CachedMediaLink(
      url: url,
      headers: headers,
      savedAt: DateTime.now(),
      expiresAt: expiresAt,
    );
  }

  @override
  void remove(String key) {
    removeCount++;
    items.remove(key);
  }

  @override
  Future<void> flushNow() async {}
}

/// 假本地代理：只记录调用，不做任何网络/IO。
class _FakeProxy implements PlaybackProxy {
  final List<String> calls = [];
  final List<String> registeredKeys = [];
  String? localFileUrlResult;
  String? fileSourceUrlResult = 'http://127.0.0.1:1/filesrc/token';
  int? lastFileSourceId;
  String? lastStreamUrl;
  String? lastStreamRemoteUrl;
  Map<String, String>? lastStreamHeaders;
  final List<String> evicted = [];
  int prefetchAudioCount = 0;
  final List<String> prefetchedCovers = [];

  @override
  String get baseUrl => 'http://127.0.0.1:1';

  @override
  String registerTrack(
    String cacheKey, {
    required Track item,
    required String quality,
    bool auto = false,
  }) {
    calls.add('registerTrack');
    registeredKeys.add(cacheKey);
    return '$baseUrl/stream/$cacheKey';
  }

  @override
  String? localFileUrl(String path) {
    calls.add('localFileUrl');
    return localFileUrlResult;
  }

  @override
  String? fileSourceUrl(
    String cacheKey, {
    required int fileSourceId,
    required String path,
    int startMs = 0,
    int? endMs,
  }) {
    calls.add('fileSourceUrl');
    lastFileSourceId = fileSourceId;
    return fileSourceUrlResult;
  }

  @override
  String streamUrl(
    String cacheKey,
    String remoteUrl,
    Map<String, String>? headers,
  ) {
    calls.add('streamUrl');
    lastStreamUrl = cacheKey;
    lastStreamRemoteUrl = remoteUrl;
    lastStreamHeaders = headers;
    return '$baseUrl/stream/$cacheKey';
  }

  @override
  Future<void> prefetchAudio(String cacheKey) async {
    prefetchAudioCount++;
  }

  @override
  Future<void> prefetchCover(String remoteUrl) async {
    prefetchedCovers.add(remoteUrl);
  }

  @override
  Future<void> evictAudio(String cacheKey) async => evicted.add(cacheKey);

  // ---------------------------------------------------------------------------
  // 局域网投送（DLNA）
  // ---------------------------------------------------------------------------

  String? lanBaseUrlResult = 'http://192.168.1.10:1';
  bool lanListeningValue = false;
  String? lanStreamUrlResult;
  String? lanLocalFileUrlResult;
  String? lanFileSourceUrlResult;
  String? lanCoverUrlResult;
  Duration? cachedDurationResult;
  String? lastLanCoverRemoteUrl;
  final List<String> evictedForLan = [];

  @override
  Future<String?> enableLan() async {
    calls.add('enableLan');
    lanListeningValue = lanBaseUrlResult != null;
    return lanBaseUrlResult;
  }

  @override
  Future<void> disableLan() async {
    calls.add('disableLan');
    lanListeningValue = false;
  }

  @override
  String? get lanBaseUrl => lanListeningValue ? lanBaseUrlResult : null;

  @override
  bool get lanListening => lanListeningValue;

  @override
  String? lanStreamUrl(
    String cacheKey, {
    Track? item,
    String? quality,
    bool auto = false,
  }) {
    calls.add('lanStreamUrl');
    return lanStreamUrlResult ?? '${lanBaseUrlResult!}/stream/$cacheKey';
  }

  @override
  String? lanLocalFileUrl(String path) {
    calls.add('lanLocalFileUrl');
    return lanLocalFileUrlResult;
  }

  @override
  String? lanFileSourceUrl(String cacheKey, {Track? item}) {
    calls.add('lanFileSourceUrl');
    return lanFileSourceUrlResult ?? '${lanBaseUrlResult!}/filesrc/$cacheKey';
  }

  @override
  String? lanCoverUrl(String remoteUrl) {
    calls.add('lanCoverUrl');
    lastLanCoverRemoteUrl = remoteUrl;
    return lanCoverUrlResult;
  }

  @override
  Duration? cachedDuration(String cacheKey) => cachedDurationResult;
}

/// 假远端播放目标：记录控制调用，可手动推送位置/完成事件。
class _FakeRemoteTarget implements PlaybackTarget {
  final List<String> calls = [];
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final completedCtrl = StreamController<PlaybackCompleted>.broadcast();
  final advancedCtrl = StreamController<void>.broadcast();

  @override
  String get targetId => 'remote-1';
  @override
  String get displayName => '客厅音箱';
  @override
  bool get isRemote => true;
  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<PlaybackCompleted> get completedStream => completedCtrl.stream;
  @override
  Stream<void> get advancedStream => advancedCtrl.stream;

  @override
  bool playing = false;
  @override
  bool buffering = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;

  String? openedUrl;
  PlaybackMedia? openedMedia;
  bool disposed = false;

  @override
  Future<void> open(PlaybackMedia media) async {
    calls.add('open');
    openedUrl = media.url;
    openedMedia = media;
  }

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async => calls.add('seek');
  @override
  Future<void> setVolume(double volume) async => calls.add('setVolume');
  @override
  Future<void> dispose() async {
    disposed = true;
    await positionCtrl.close();
    await durationCtrl.close();
    await playingCtrl.close();
    await bufferingCtrl.close();
    await completedCtrl.close();
    await advancedCtrl.close();
  }
}

/// 最小假输出：编排器测试只关心播放意图状态能否初始化。
class _FakeOutput implements PlaybackOutput {
  final positionCtrl = StreamController<Duration>.broadcast();
  final durationCtrl = StreamController<Duration>.broadcast();
  final playingCtrl = StreamController<bool>.broadcast();
  final bufferingCtrl = StreamController<bool>.broadcast();
  final volumeCtrl = StreamController<double>.broadcast();
  final speedCtrl = StreamController<double>.broadcast();

  @override
  Stream<Duration> get positionStream => positionCtrl.stream;
  @override
  Stream<Duration> get durationStream => durationCtrl.stream;
  @override
  Stream<Duration> get effectiveDurationStream => durationCtrl.stream;
  @override
  Stream<bool> get playingStream => playingCtrl.stream;
  @override
  Stream<bool> get bufferingStream => bufferingCtrl.stream;
  @override
  Stream<double> get volumeStream => volumeCtrl.stream;
  @override
  Stream<double> get speedStream => speedCtrl.stream;

  @override
  bool get playing => false;
  @override
  bool get buffering => false;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => Duration.zero;
  @override
  Duration get effectiveDuration => Duration.zero;
  @override
  double get volume => 100;
  @override
  bool get muted => false;
  @override
  double get speed => 1;
  @override
  bool get isRemote => false;
  @override
  String? get remoteName => null;

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> toggleMute() async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  void updateQueueIndex(int index) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LibraryDatabase db;
  late ProviderContainer container;
  late _FakeHost host;
  late _FakeProxy proxy;
  late PlaybackOrchestrator orchestrator;

  Track track({
    String id = 't1',
    String title = '晴天',
    String? pluginId = 'p1',
    List<TrackSource>? sources,
    Duration? duration,
  }) => Track(
    title: title,
    artists: const ['周杰伦'],
    artwork: 'https://example.com/cover.jpg',
    duration: duration,
    trackSources:
        sources ?? [TrackSource(id: id, pluginId: pluginId, sourceKey: 'kw')],
  );

  setUp(() async {
    db = LibraryDatabase.memory();
    host = _FakeHost();
    proxy = _FakeProxy();
    PluginRepository.attachDatabase(db);
    PluginRepository.resetInstance();
    final repo = await PluginRepository.open();
    PluginRepository.resetInstance();
    container = ProviderContainer(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        pluginRepositoryProvider.overrideWith((ref) async => repo),
        networkStatusProvider.overrideWith(_AlwaysOnline.new),
        playbackForegroundProvider.overrideWith(_AlwaysForeground.new),
        playbackOutputProvider.overrideWithValue(_FakeOutput()),
      ],
    );
    orchestrator = PlaybackOrchestrator(
      ref: container.read(Provider((ref) => ref)),
      host: host,
      proxy: proxy,
      resolver: SourceResolver(container.read(Provider((ref) => ref))),
    );
  });

  tearDown(() async {
    orchestrator.dispose();
    container.dispose();
    await host.close();
    await db.close();
  });

  group('代理路径', () {
    test('只登记曲目并 open 本地地址，不等待取链', () async {
      final item = track();
      await orchestrator.playItem(item);

      expect(proxy.calls, contains('registerTrack'));
      expect(proxy.prefetchAudioCount, 1, reason: '预热取链应发起但不得阻塞 open');
      expect(host.openedUrls.single, startsWith(proxy.baseUrl));
      expect(host.calls, ['open']);
      expect(container.read(nowPlayingProvider)?.title, '晴天');
    });

    test('代理路径成功后复位播放阶段并预取下一首', () async {
      final item = track();
      container.read(playQueueProvider.notifier).setAll([
        item,
        track(id: 't2', title: '七里香'),
      ]);
      await orchestrator.playItem(item);

      expect(container.read(playbackStageProvider), PlaybackStage.idle);
      // 预取下一首会登记下一首的曲目（fire-and-forget，稍等一个微任务）。
      await Future<void>.delayed(Duration.zero);
      expect(proxy.registeredKeys.length, greaterThanOrEqualTo(2));
    });
  });

  group('本地归档与文件源', () {
    test('本地归档可用时优先于插件取链', () async {
      proxy.localFileUrlResult = '${proxy.baseUrl}/local/token';
      final item = track(
        sources: const [
          TrackSource(id: '/tmp/a.flac', pluginId: kLocalPluginId),
        ],
      );
      await orchestrator.playItem(item);

      expect(host.openedUrls.single, '${proxy.baseUrl}/local/token');
      expect(proxy.calls, contains('localFileUrl'));
      expect(proxy.calls, isNot(contains('registerTrack')));
    });

    test('文件源来源直接走 filesrc 地址并带 CUE 区间', () async {
      final item = track(
        sources: const [
          TrackSource(
            id: 'song.flac',
            originKind: kOriginKindFile,
            fileSourceId: 7,
            filePath: 'song.flac',
            originKey: 'file:song.flac',
            startMs: 1000,
            endMs: 5000,
          ),
        ],
      );
      await orchestrator.playItem(item);

      expect(host.openedUrls.single, startsWith('${proxy.baseUrl}/filesrc/'));
      expect(proxy.lastFileSourceId, 7);
      expect(host.lastStart, const Duration(milliseconds: 1000));
      expect(host.lastEnd, const Duration(milliseconds: 5000));
      expect(proxy.calls, isNot(contains('registerTrack')));
    });
  });

  group('直连回退（代理不可用）', () {
    test('没有代理时直接取链并交给引擎', () async {
      final dir = await Directory.systemTemp.createTemp('pomelo_orch_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/song.flac');
      await file.writeAsBytes([1, 2, 3, 4]);

      final noProxy = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: null,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
      );
      addTearDown(noProxy.dispose);

      final item = track(
        sources: [TrackSource(id: file.path, pluginId: kLocalPluginId)],
      );
      await noProxy.playItem(item);
      expect(host.openedUrls.single, file.path);
      expect(proxy.calls, isEmpty);
    });
  });

  group('代次守卫', () {
    test('快速切歌时旧请求晚到会被丢弃', () async {
      final first = track(id: 't1', title: '第一首');
      final second = track(id: 't2', title: '第二首');

      // 先让第一次播放的仓库初始化被挂起，再发起第二次播放。
      final gate = Completer<PluginRepository>();
      final slowContainer = ProviderContainer(
        overrides: [
          libraryDatabaseProvider.overrideWithValue(db),
          pluginRepositoryProvider.overrideWith((ref) => gate.future),
        ],
      );
      addTearDown(slowContainer.dispose);
      final slowOrch = PlaybackOrchestrator(
        ref: slowContainer.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(slowContainer.read(Provider((ref) => ref))),
      );
      addTearDown(slowOrch.dispose);

      final p1 = slowOrch.playItem(first);
      // 立即切到第二首（同代次机制会作废第一次请求）。
      final p2 = slowOrch.playItem(second);
      gate.complete(await PluginRepository.open());
      await Future.wait([p1, p2]);

      // 旧请求在 await 后已过期，不应覆盖当前曲目。
      expect(slowContainer.read(nowPlayingProvider)?.title, '第二首');
    });
  });

  group('刷新当前曲目', () {
    test('刷新保留当前位置并重新登记曲目', () async {
      final item = track(duration: const Duration(minutes: 4));
      container.read(nowPlayingProvider.notifier).set(item);
      host.position = const Duration(seconds: 30);

      final ok = await orchestrator.refreshCurrent();

      expect(ok, isTrue);
      expect(host.expectSeekCalled, isTrue);
      expect(host.lastSeek, const Duration(seconds: 30));
      expect(proxy.calls, contains('registerTrack'));
    });

    test('没有当前曲目时刷新返回 false', () async {
      expect(await orchestrator.refreshCurrent(), isFalse);
    });
  });

  group('播放完成', () {
    test('正常播完自动切下一首', () async {
      final first = track(id: 't1', title: '第一首');
      final second = track(id: 't2', title: '第二首');
      container.read(playQueueProvider.notifier).setAll([first, second]);
      container.read(nowPlayingProvider.notifier).set(first);
      await orchestrator.playItem(first);

      orchestrator.onPlaybackCompleted(
        const PlaybackCompleted(
          position: Duration(seconds: 200),
          duration: Duration(seconds: 210),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(container.read(playQueueProvider.notifier).index, 1);
      expect(container.read(nowPlayingProvider)?.title, '第二首');
    });

    test('提前截断按失败处理，不切下一首', () async {
      final first = track(id: 't1', title: '第一首');
      final second = track(id: 't2', title: '第二首');
      container.read(playQueueProvider.notifier).setAll([first, second]);
      container.read(nowPlayingProvider.notifier).set(first);
      await orchestrator.playItem(first);

      orchestrator.onPlaybackCompleted(
        const PlaybackCompleted(
          position: Duration(seconds: 10),
          duration: Duration(seconds: 200),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(container.read(playQueueProvider.notifier).index, 0);
      expect(proxy.evicted, isNotEmpty, reason: '截断流应按曲目缓存键淘汰坏缓存');
    });
  });

  group('暂停/继续', () {
    test('已加载时暂停直接调用引擎 pause', () async {
      final item = track();
      container.read(playQueueProvider.notifier).setAll([item]);
      await orchestrator.playItem(item);
      container.read(playbackIntentProvider.notifier).setOptimistic(true);

      await orchestrator.togglePlay();

      expect(host.calls.last, 'pause');
    });

    test('长时间后台后恢复播放会刷新代理曲目上下文并刷新封面预取', () async {
      final item = track();
      container.read(playQueueProvider.notifier).setAll([item]);
      await orchestrator.playItem(item);
      // 模拟引擎里已加载当前曲且已有可播时长。
      host.loadedId = item.identity;
      host.playing = false;
      host.duration = const Duration(seconds: 200);
      host.calls.clear();
      proxy.calls.clear();
      proxy.prefetchedCovers.clear();

      // 模拟后台时运行期上下文被清：恢复前应重新登记曲目并预取封面。
      container.read(playbackIntentProvider.notifier).setOptimistic(false);
      await orchestrator.togglePlay();

      expect(proxy.calls, contains('registerTrack'));
      expect(proxy.prefetchedCovers, contains(item.artwork));
      expect(host.calls, contains('play'));
    });

    test('系统媒体控制触发播放前也会刷新代理登记', () async {
      final item = track();
      container.read(playQueueProvider.notifier).setAll([item]);
      container.read(nowPlayingProvider.notifier).set(item);
      proxy.calls.clear();
      proxy.prefetchedCovers.clear();

      orchestrator.refreshCurrentProxyRegistration();

      expect(proxy.calls, contains('registerTrack'));
      expect(proxy.prefetchedCovers, contains(item.artwork));
    });
  });

  group('远端投送', () {
    test('投送时停本地引擎、开启 LAN、绑定远端并通知输出切换', () async {
      final item = track();
      final remote = _FakeRemoteTarget();
      PlaybackTarget? bound;
      final castOrch = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
        remoteTargetFactory: (key) async => remote,
        remoteMediaPlanner: (item, proxy) async => PlaybackMedia(
          id: item.identity,
          url: 'http://192.168.1.10:1/stream/${item.identity}',
          title: item.title,
        ),
        onRemoteTargetChanged: (target) => bound = target,
      );
      addTearDown(castOrch.dispose);

      final ok = await castOrch.castToRemote('remote-1', item: item);
      expect(ok, isTrue);
      expect(host.calls, contains('stop'));
      expect(proxy.calls, contains('enableLan'));
      expect(remote.calls, ['open']);
      expect(remote.openedUrl, contains('192.168.1.10'));
      expect(bound, same(remote));
      expect(castOrch.isCastingRemote, isTrue);
    });

    test('远端播完触发自动切下一首', () async {
      final first = track(id: 't1', title: '第一首');
      final second = track(id: 't2', title: '第二首');
      container.read(playQueueProvider.notifier).setAll([first, second]);
      final remote = _FakeRemoteTarget();
      final castOrch = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
        remoteTargetFactory: (key) async => remote,
        remoteMediaPlanner: (item, proxy) async => PlaybackMedia(
          id: item.identity,
          url: 'http://192.168.1.10:1/stream/${item.identity}',
          title: item.title,
        ),
      );
      addTearDown(castOrch.dispose);

      await castOrch.castToRemote('remote-1', item: first);
      remote.completedCtrl.add(
        const PlaybackCompleted(
          position: Duration(seconds: 200),
          duration: Duration(seconds: 210),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(container.read(playQueueProvider.notifier).index, 1);
      expect(container.read(nowPlayingProvider)?.title, '第二首');
    });

    test('停止投送切回本地并关闭 LAN', () async {
      final item = track();
      final remote = _FakeRemoteTarget();
      PlaybackTarget? bound;
      final castOrch = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
        remoteTargetFactory: (key) async => remote,
        remoteMediaPlanner: (item, proxy) async => PlaybackMedia(
          id: item.identity,
          url: 'http://192.168.1.10:1/stream/${item.identity}',
          title: item.title,
        ),
        onRemoteTargetChanged: (target) => bound = target,
      );
      addTearDown(castOrch.dispose);

      await castOrch.castToRemote('remote-1', item: item);
      await castOrch.stopRemoteCast();

      expect(remote.calls, contains('stop'));
      expect(remote.disposed, isTrue);
      expect(proxy.calls, contains('disableLan'));
      expect(bound, isNull);
      expect(castOrch.isCastingRemote, isFalse);
    });

    test('投送态 togglePlay 按远端真实状态发 pause，不再重复发 Play', () async {
      final item = track();
      final remote = _FakeRemoteTarget()..playing = true;
      final castOrch = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
        remoteTargetFactory: (key) async => remote,
        remoteMediaPlanner: (item, proxy) async => PlaybackMedia(
          id: item.identity,
          url: 'http://192.168.1.10:1/stream/${item.identity}',
          title: item.title,
        ),
      );
      addTearDown(castOrch.dispose);

      await castOrch.castToRemote('remote-1', item: item);
      // 投送后本地引擎已停止，host.playing 恒为 false；远端正在播放。
      container.read(playbackIntentProvider.notifier).clear();
      remote.calls.clear();
      await castOrch.togglePlay();

      expect(remote.calls, ['pause']);
    });

    test('系统媒体控制暂停/播放在投送态转发到远端', () async {
      final item = track();
      final remote = _FakeRemoteTarget();
      final castOrch = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(container.read(Provider((ref) => ref))),
        remoteTargetFactory: (key) async => remote,
        remoteMediaPlanner: (item, proxy) async => PlaybackMedia(
          id: item.identity,
          url: 'http://192.168.1.10:1/stream/${item.identity}',
          title: item.title,
        ),
      );
      addTearDown(castOrch.dispose);

      expect(await castOrch.handleSystemTransport(false), isFalse);

      await castOrch.castToRemote('remote-1', item: item);
      remote.calls.clear();
      expect(await castOrch.handleSystemTransport(false), isTrue);
      expect(await castOrch.handleSystemTransport(true), isTrue);
      expect(remote.calls, ['pause', 'play']);
    });
  });

  group('未入库曲目切换来源', () {
    test('重排来源并重播，队列与当前曲目同步', () async {
      MediaLinkCache.instance = null;
      addTearDown(() => MediaLinkCache.instance = null);
      final item = track(
        sources: [
          TrackSource(id: 'a1', pluginId: 'p1'),
          TrackSource(id: 'b1', pluginId: 'p2'),
        ],
      );
      container.read(playQueueProvider.notifier).setAll([item]);
      container.read(nowPlayingProvider.notifier).set(item);

      final ok = await orchestrator.switchSource(item, 'p2:b1');
      expect(ok, isTrue);

      final current = container.read(nowPlayingProvider)!;
      expect(current.identity, 'p2:b1');
      expect(current.trackSources.map((s) => s.identity).toList(), [
        'p2:b1',
        'p1:a1',
      ]);
      expect(container.read(playQueueProvider).single.identity, 'p2:b1');
      // 新旧来源的缓存键都要淘汰。
      expect(proxy.evicted, hasLength(2));
      expect(host.openedUrls, isNotEmpty);
    });

    test('目标来源不存在时返回 false 且不重播', () async {
      final item = track(
        sources: [
          TrackSource(id: 'a1', pluginId: 'p1'),
          TrackSource(id: 'b1', pluginId: 'p2'),
        ],
      );
      final ok = await orchestrator.switchSource(item, 'p9:zz');
      expect(ok, isFalse);
      expect(host.openedUrls, isEmpty);
    });
  });

  group('注入链接缓存端口', () {
    test('刷新与链接过期淘汰写入注入端口，不依赖全局单例', () async {
      MediaLinkCache.instance = null;
      addTearDown(() => MediaLinkCache.instance = null);
      final store = _MemoryLinkStore();
      final item = track();
      container.read(nowPlayingProvider.notifier).set(item);
      final injected = PlaybackOrchestrator(
        ref: container.read(Provider((ref) => ref)),
        host: host,
        proxy: proxy,
        resolver: SourceResolver(
          container.read(Provider((ref) => ref)),
          linkCache: store,
        ),
        linkCache: store,
      );
      addTearDown(injected.dispose);

      await injected.refreshCurrent();
      final key = injected.resolver.mediaKey(item);
      expect(store.removeCount, greaterThanOrEqualTo(1));
      expect(MediaLinkCache.instance, isNull);

      final before = store.removeCount;
      injected.handleLinkExpired(key, 'cache-id');
      expect(store.removeCount, before + 1);
      expect(MediaLinkCache.instance, isNull);
    });
  });
}
