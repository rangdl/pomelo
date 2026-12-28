import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/application/player_actions.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/playback/data/audio_player_service.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/features/playback/data/playback_proxy_adapter.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/domain/resolved_source.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 内存版链接缓存端口。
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

/// 只用于触发 provider 装配的播放器替身：所有成员由 noSuchMethod 吞掉。
class _StubAudioPlayer implements AudioPlayerService {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// 最小假输出：provider 装配只关心流存在。
class _FakeOutput implements PlaybackOutput {
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<Duration> get effectiveDurationStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<bool> get bufferingStream => const Stream.empty();
  @override
  Stream<double> get volumeStream => const Stream.empty();
  @override
  Stream<double> get speedStream => const Stream.empty();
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

Future<PluginRepository> _emptyRepo() async {
  final db = LibraryDatabase.memory();
  PluginRepository.attachDatabase(db);
  PluginRepository.resetInstance();
  final repo = await PluginRepository.open();
  PluginRepository.resetInstance();
  return repo;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    MediaLinkCache.instance = null;
  });

  Track track() => Track(
    title: '晴天',
    artists: const ['周杰伦'],
    trackSources: const [
      TrackSource(id: 't1', pluginId: 'p1', sourceKey: 'kw'),
    ],
  );

  group('SourceResolver 注入链接缓存端口', () {
    test('清空全局实例后仍命中注入缓存，且写入注入端口', () async {
      MediaLinkCache.instance = null;
      final store = _MemoryLinkStore();
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final resolver = container.read(
        Provider((ref) => SourceResolver(ref, linkCache: store)),
      );
      final item = track();
      final key = resolver.mediaKey(item);
      store.put(key, 'http://cached.example/a.mp3', {'Referer': 'r'});

      final resolved = await resolver.resolve(await _emptyRepo(), item);
      expect(resolved.url, 'http://cached.example/a.mp3');
      expect(resolved.headers, {'Referer': 'r'});

      resolver.remember(
        'written-key',
        ResolvedSource('http://cached.example/b.mp3', null),
      );
      expect(store.get('written-key')?.url, 'http://cached.example/b.mp3');
      expect(MediaLinkCache.instance, isNull);
    });
  });

  group('playerActionsProvider 注入代理与链接缓存端口', () {
    test('清空全局代理单例后仍使用注入的代理实例', () async {
      MediaLinkCache.instance = null;
      MediaProxyServer.instance = null;
      final tmp = await Directory.systemTemp.createTemp('pomelo_actions_port');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
      final store = await SettingsStore.open();
      final server = (await MediaProxyServer.start())!;
      final linkStore = _MemoryLinkStore();
      server.linkCache = linkStore;

      final container = ProviderContainer(
        overrides: [
          audioPlayerProvider.overrideWithValue(_StubAudioPlayer()),
          playbackOutputProvider.overrideWithValue(_FakeOutput()),
          settingsStoreProvider.overrideWithValue(store),
          mediaLinkStoreProvider.overrideWithValue(linkStore),
          mediaProxyServerProvider.overrideWithValue(server),
        ],
      );
      addTearDown(container.dispose);

      final actions = container.read(playerActionsProvider);
      final proxy = actions.orchestrator.proxy;
      expect(proxy, isA<MediaProxyAdapter>());
      expect(proxy!.baseUrl, server.baseUrl);
      // 注入的代理已接上编排层的取链回调，不再依赖全局单例。
      expect(server.trackResolver, isNotNull);
      expect(MediaProxyServer.instance, isNull);
      expect(MediaLinkCache.instance, isNull);
    });
  });
}
