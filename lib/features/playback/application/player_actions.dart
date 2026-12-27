import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../data/audio_player_service.dart';
import '../data/media_proxy_server.dart';
import '../application/active_playback_output.dart';
import '../data/playback_proxy_adapter.dart';
import '../domain/playback_ports.dart';
import '../presentation/playback_providers.dart';
import 'playback_orchestrator.dart';
import 'source_resolver.dart';

/// 播放操作的薄门面：只把调用转给 [PlaybackOrchestrator]。
///
/// 保留这个类是为了让 UI 侧的 `playerActionsProvider` 调用点保持不变；
/// 真正的播放流程、来源规划、失败恢复、队列操作都在编排层与各自的
/// 控制器里，这里不再堆逻辑。
class PlayerActions {
  PlayerActions(this._orchestrator);

  final PlaybackOrchestrator _orchestrator;

  PlaybackOrchestrator get orchestrator => _orchestrator;

  Future<void> playItem(Track item, {bool auto = false}) =>
      _orchestrator.playItem(item, auto: auto);

  Future<void> safePlay(Track item, {bool auto = false}) =>
      _orchestrator.safePlay(item, auto: auto);

  Future<void> playFromList(List<Track> items, int index) =>
      _orchestrator.playFromList(items, index);

  Future<void> playAll(List<Track> items) => _orchestrator.playAll(items);

  Future<void> shufflePlay(List<Track> items) =>
      _orchestrator.shufflePlay(items);

  void enqueue(List<Track> items) => _orchestrator.enqueue(items);

  void playNext(List<Track> items) => _orchestrator.playNext(items);

  Future<void> togglePlay() => _orchestrator.togglePlay();

  Future<void> skip({required bool next, bool auto = false}) =>
      _orchestrator.skip(next: next, auto: auto);

  Future<bool> switchSource(Track item, String identity) =>
      _orchestrator.switchSource(item, identity);

  Future<bool> refreshCurrent() => _orchestrator.refreshCurrent();

  Future<void> prefetchNext() => _orchestrator.prefetchNext();

  Future<ProxiedSource?> resolveForProxy(
    Track item,
    String quality, {
    required void Function(MediaResolveProgress progress) onProgress,
  }) => _orchestrator.resolveForProxy(item, quality, onProgress: onProgress);

  void reportResolveProgress(String cacheKey, MediaResolveProgress progress) =>
      _orchestrator.reportResolveProgress(cacheKey, progress);

  void handleLinkExpired(String? cacheKey, String cacheId) =>
      _orchestrator.handleLinkExpired(cacheKey, cacheId);

  void onPlaybackAdvanced() => _orchestrator.onPlaybackAdvanced();

  void refreshCurrentProxyRegistration() =>
      _orchestrator.refreshCurrentProxyRegistration();

  Future<Track?> lookupTrackForProxy({
    required String cacheKey,
    String? identity,
    int? trackId,
  }) => _orchestrator.lookupTrackForProxy(
    cacheKey: cacheKey,
    identity: identity,
    trackId: trackId,
  );

  void onPlaybackCompleted(PlaybackCompleted event) =>
      _orchestrator.onPlaybackCompleted(event);

  void onResolveFailuresExhausted(int limit) =>
      _orchestrator.onResolveFailuresExhausted(limit);

  void syncLocalSource(String cacheKey, Track updated) =>
      _orchestrator.syncLocalSource(cacheKey, updated);

  /// 投送当前曲目到远端设备；地址构造与目标工厂由装配层注入。
  Future<bool> castToRemote(String targetKey, {Track? item}) =>
      _orchestrator.castToRemote(targetKey, item: item);

  /// 停止远端投送并切回本地引擎。
  Future<void> stopRemoteCast() => _orchestrator.stopRemoteCast();

  /// 当前是否在远端设备上播放。
  bool get isCastingRemote => _orchestrator.isCastingRemote;

  void dispose() => _orchestrator.dispose();
}

final playerActionsProvider = Provider<PlayerActions>((ref) {
  final host = _AudioPlayerHost(ref.read(audioPlayerProvider));
  final server = ref.watch(mediaProxyServerProvider);
  final linkStore = ref.watch(mediaLinkStoreProvider);
  final output = ref.read(playbackOutputProvider);
  final orchestrator = PlaybackOrchestrator(
    ref: ref,
    host: host,
    proxy: server == null ? null : MediaProxyAdapter(server),
    resolver: SourceResolver(ref, linkCache: linkStore),
    linkCache: linkStore,
    remoteTargetFactory: ref.read(remoteTargetFactoryProvider),
    remoteMediaPlanner: ref.read(remoteMediaPlannerProvider),
    onRemoteTargetChanged: (target) {
      if (output is ActivePlaybackOutput) {
        output.bindRemote(target);
      }
    },
  );
  final actions = PlayerActions(orchestrator);

  final player = ref.read(audioPlayerProvider);
  player.onPlaybackCompleted = orchestrator.onPlaybackCompleted;
  player.skipCallback = (next) {
    orchestrator.skip(next: next);
  };
  player.onPlaybackAdvanced = orchestrator.onPlaybackAdvanced;
  player.onBeforePlay = orchestrator.refreshCurrentProxyRegistration;
  player.onTransportCommand = orchestrator.handleSystemTransport;

  // 把「取链 + 兜底」注入本地代理：播放器只拿虚拟路径，代理自己决定
  // 用本地缓存、链接缓存还是现取链。
  if (server != null) {
    server.trackResolver = orchestrator.resolveForProxy;
    server.trackLookup = orchestrator.lookupTrackForProxy;
    server.onResolveProgress = orchestrator.reportResolveProgress;
    server.onLinkExpired = orchestrator.handleLinkExpired;
    server.consecutiveFailureLimit = ref
        .read(consecutiveFailureLimitProvider)
        .value;
    server.onResolveFailuresExhausted = orchestrator.onResolveFailuresExhausted;
    server.onAudioArchived = orchestrator.syncLocalSource;
    ref.listen(consecutiveFailureLimitProvider, (_, next) {
      server.consecutiveFailureLimit = next.value;
    });
  }
  ref.onDispose(orchestrator.dispose);
  return actions;
});

/// 把 [AudioPlayerService] 适配成编排层的 [PlaybackHost] 端口。
class _AudioPlayerHost implements PlaybackHost {
  _AudioPlayerHost(this._engine);

  final AudioPlayerService _engine;

  @override
  String? get loadedId => _engine.loadedId;

  @override
  bool hasLoaded(String? id) => _engine.hasLoaded(id);

  @override
  bool get userPaused => _engine.userPaused;

  @override
  Duration? resumePositionFor(String id) => _engine.resumePositionFor(id);

  @override
  void clearResumeState() => _engine.clearResumeState();

  @override
  void expectSeekTo(Duration target) => _engine.expectSeekTo(target);

  @override
  void clearSeekExpectation() => _engine.clearSeekExpectation();

  @override
  Future<bool> waitUntilReady({
    Duration timeout = const Duration(seconds: 8),
  }) => _engine.waitUntilReady(timeout: timeout);

  @override
  void updateQueueIndex(int index) => _engine.updateQueueIndex(index);

  @override
  Stream<Duration> get positionStream => _engine.positionStream;

  @override
  Stream<Duration> get durationStream => _engine.durationStream;

  @override
  Stream<bool> get playingStream => _engine.playingStream;

  @override
  Stream<bool> get bufferingStream => _engine.bufferingStream;

  @override
  Stream<PlaybackCompleted> get playbackCompletedStream =>
      _engine.playbackCompletedStream;

  @override
  Stream<void> get advancedStream => _engine.advancedStream;

  @override
  bool get playing => _engine.playing;

  @override
  bool get buffering => _engine.buffering;

  @override
  Duration get position => _engine.position;

  @override
  Duration get duration => _engine.duration;

  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) => _engine.open(url, headers: headers, meta: meta, start: start, end: end);

  @override
  Future<void> play() => _engine.play();

  @override
  Future<void> pause() => _engine.pause();

  @override
  Future<void> stop() => _engine.stop();

  @override
  Future<void> seek(Duration position) => _engine.seek(position);

  @override
  Future<void> setVolume(double volume) => _engine.setVolume(volume);
}
