import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../domain/play_mode.dart';
import '../domain/playback_completed.dart';
import '../domain/playback_ports.dart';
import '../domain/playback_target.dart';
import '../data/media_link_cache.dart';
import '../data/media_proxy_models.dart';
import '../domain/resolved_source.dart';
import '../presentation/playback_providers.dart';
import 'failure_recovery_controller.dart';
import 'playback_session.dart';
import 'queue_controller.dart';
import 'queue_library_linker.dart';
import 'source_plan.dart';
import 'source_resolver.dart';

/// 远端投送目标的工厂：由装配层注入（`features/playback` 不依赖
/// `features/dlna`）。返回 null 表示该设备不可用/无法构造目标。
typedef RemoteTargetFactory = Future<PlaybackTarget?> Function(
  String targetKey,
);

/// 远端投送时构造媒体请求的规划器：由装配层注入，复用 `SourcePlanner`
/// 的局域网地址规则（同样不直接依赖 dlna 模块）。
typedef RemoteMediaPlanner = Future<PlaybackMedia?> Function(
  Track item,
  PlaybackProxy? proxy,
);

/// 播放编排层：唯一播放入口。
///
/// 负责把「一首歌」变成「播放目标上的一个地址」：
/// - 播放会话与代次守卫（快速切歌时旧请求直接丢弃）；
/// - 四选一地址构造：本地归档 → 文件源 → 代理登记 → 直连回退；
/// - 打开媒体、失败恢复、自动切歌、队列操作、换源与刷新；
/// - 本地引擎与远端投送目标二选一（同一时间只有一个活动目标）。
///
/// **流程形态是固定的，改动前先读 ARCHITECTURE.md §6.5：**
///
/// ```
/// 构造本地代理地址 → 交给播放目标 → 结束
/// ```
///
/// 取链、兜底、边边存全在代理的 HTTP 请求里完成，这里不等待、不确认。
/// 取链成败计数也完全在代理层，这里不参与。
class PlaybackOrchestrator {
  PlaybackOrchestrator({
    required this.ref,
    required this.host,
    required this.proxy,
    required this.resolver,
    this.linkCache,
    this.remoteTargetFactory,
    this.remoteMediaPlanner,
    this.onRemoteTargetChanged,
  }) {
    _planner = SourcePlanner(resolver);
    _recovery = FailureRecoveryController(
      ref: ref,
      host: host,
      trackFields: trackFields,
      safePlay: safePlay,
      skip: skip,
    );
    _queue = QueueController(ref, safePlay: safePlay);
  }

  final Ref ref;
  final PlaybackHost host;
  final PlaybackProxy? proxy;
  final SourceResolver resolver;

  /// 可注入的链接缓存端口；为 null 时回退到全局实例（兼容现有单测）。
  final MediaLinkStore? linkCache;

  MediaLinkStore? get _links => linkCache ?? MediaLinkCache.instance;

  /// 远端投送目标工厂（装配层注入）；为 null 时无法投送。
  final RemoteTargetFactory? remoteTargetFactory;

  /// 远端投送媒体规划器（装配层注入）。
  final RemoteMediaPlanner? remoteMediaPlanner;

  /// 活动目标切换通知：投送时传远端目标，停止投送时传 null（切回本地）。
  final void Function(PlaybackTarget? remote)? onRemoteTargetChanged;

  late final SourcePlanner _planner;
  late final FailureRecoveryController _recovery;
  late final QueueController _queue;

  /// 播放会话与代次守卫。
  final PlaybackSessionTracker _session = PlaybackSessionTracker();

  /// 当前活动播放目标：本地引擎或远端渲染器。
  PlaybackTarget? _activeTarget;

  /// 远端目标的事件订阅。
  final List<StreamSubscription<Object?>> _remoteSubs = [];

  /// 当前是否处于远端投送。
  bool get isCastingRemote => _activeTarget != null;

  /// 当前远端目标；未投送时为 null。
  PlaybackTarget? get remoteTarget => _activeTarget;

  // ---------------------------------------------------------------------------
  // 对外入口
  // ---------------------------------------------------------------------------

  /// 解析并播放一首歌（不改变队列）。
  ///
  /// [auto] 为 true 表示「顺序播放自动切歌」触发。
  Future<void> playItem(Track item, {bool auto = false}) async {
    // 同步自增，保证「后点的歌」代次更高（不能放在 await 之后）。
    final session = _session.start(item, auto: auto);
    // 开启一条播放链路：从点歌到出声的所有日志都带同一个 trace。
    await AppLogger.instance.runWithTrace(auto ? 'auto' : 'play', (
      trace,
    ) async {
      AppLogger.instance.info(
        LogModule.playback,
        auto ? '自动切歌' : '开始播放',
        fields: {
          ...trackFields(item),
          'plugin': item.pluginId ?? '未知',
          'quality': ref.read(audioQualityProvider).musicFreeValue,
        },
        trace: trace,
      );
      await _playItemBody(session, trace: trace);
    });
  }

  /// 播放/暂停切换。
  ///
  /// 恢复的快照只有元信息、播放器里并没有真正加载过媒体；此时点「播放」需
  /// 重新解析并加载当前曲，而不是对空播放器调 play()。
  Future<void> togglePlay() async {
    final current = ref.read(playQueueProvider.notifier).current;
    final fallback = ref.read(nowPlayingProvider);
    final target = current ?? fallback;
    if (target == null) return;
    final currentId = _playerKeyOf(target);

    // 以「用户看到的状态」为准：点击后图标已乐观切换，不能被播放器尚未
    // 更新的真实状态误判成同向重复点击。
    //
    // 投送时本地引擎已被停掉（`host.playing` 恒为 false），真实状态必须读
    // 活动的远端目标，否则点暂停会被判成「未播放」而再发一次 Play。
    final displayedPlaying =
        ref.read(playbackIntentProvider) ??
        (_activeTarget?.playing ?? host.playing);

    // 暂停：图标立即切回，真实暂停在后台完成。
    if (displayedPlaying) {
      ref.read(playbackIntentProvider.notifier).setOptimistic(false);
      final remote = _activeTarget;
      if (remote != null) {
        await remote.pause();
        return;
      }
      if (host.hasLoaded(currentId)) {
        await host.pause();
      } else {
        // 还在解析 / 未加载：取消这次播放请求即可。
        _session.invalidate();
        ref.read(playbackStageProvider.notifier).reset();
      }
      return;
    }

    // 播放：图标立即切到暂停，取链在后台继续（失败会回滚并提示）。
    ref.read(playbackIntentProvider.notifier).setOptimistic(true);
    final remote = _activeTarget;
    if (remote != null) {
      await remote.play();
      return;
    }
    // 「已加载」还要确认引擎里确有可播媒体：iOS 重启后首次 open 可能
    // 返回成功但没解析出时长（duration 恒为 0），此时直接 play() 会空转。
    final engineReady =
        host.hasLoaded(currentId) &&
        (host.playing || host.duration > Duration.zero);
    if (engineReady) {
      // 长时间后台后代理里的条目可能已过期/被淘汰；恢复播放前同步刷新
      // 登记，避免 mpv 重新请求原代理地址时拿到 404。这里只构造地址，
      // 不 await 取链、不重开（遵守 ARCHITECTURE.md §6.5）。
      _refreshProxyRegistration(target);
      await host.play();
      return;
    }
    // 尚未加载（如重启后恢复的快照、或点的是队列里另一首）：重新解析并播放。
    // 若是恢复的当前曲，从上次退出的位置继续，而不是从头开始。
    final resumeAt = host.resumePositionFor(currentId);
    await safePlay(target);
    // safePlay 内部会自增代次；若期间用户又点了别的歌，这里不应再把旧曲的
    // 恢复位置 seek 到新曲上——只有引擎确实加载的仍是目标曲才续播。
    if (resumeAt != null && host.hasLoaded(currentId)) {
      // 先等链路流出数据再 seek，避免冷启动时 Range 请求打在 TLS 握手上。
      // 等不到（超时）也照常 seek：宁可冒一次失败，也不能让续播永远不生效。
      await host.waitUntilReady();
      if (!host.hasLoaded(currentId)) return;
      await host.seek(resumeAt);
      host.clearResumeState();
    }
  }

  /// 供引擎层在系统媒体控制 / 打断恢复触发 `play()` 前刷新代理上下文。
  void refreshCurrentProxyRegistration() {
    final target =
        ref.read(playQueueProvider.notifier).current ??
        ref.read(nowPlayingProvider);
    if (target != null) _refreshProxyRegistration(target);
  }

  /// 引擎已加载当前曲、直接从暂停续播前刷新代理上下文与封面预取。
  ///
  /// 代理地址由音乐信息自描述、不依赖登记表，因此这里不再需要重新登记；
  /// 只补充运行期曲目上下文并触发一次封面预取，方便长时间后台后恢复。
  void _refreshProxyRegistration(Track item) {
    final p = proxy;
    if (p == null) return;
    if (item.artwork.isNotEmpty) unawaited(p.prefetchCover(item.artwork));
    if (item.sourceOfPlugin(kLocalPluginId) != null) return;
    final hasFileSource = item.trackSources.any(
      (s) => s.isFileSource && s.pluginId != kLocalPluginId,
    );
    if (hasFileSource) return;
    if (!_planner.canProxyTrack(item)) return;
    final cacheKey = resolver.mediaKey(item);
    p.registerTrack(
      cacheKey,
      item: item,
      quality: ref.read(audioQualityProvider).musicFreeValue,
    );
    unawaited(p.prefetchAudio(cacheKey));
  }

  /// 按 URL 里的音乐信息还原曲目（代理服务端调用）。
  ///
  /// 已入库曲目按 `id` 查媒体库；未入库曲目按 `identity` 在当前播放队列
  /// 与当前曲目中查找；仍找不到时按 `cacheKey` 匹配当前曲目。查不到返回
  /// null，由代理返回 404。
  Future<Track?> lookupTrackForProxy({
    required String cacheKey,
    String? identity,
    int? trackId,
  }) async {
    if (trackId != null) {
      try {
        final repo = await ref.read(trackLibraryRepositoryProvider.future);
        final loaded = await repo.loadTrack(trackId);
        if (loaded != null) return loaded;
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '按媒体库 id 还原曲目失败',
          fields: {'trackId': '$trackId', 'kind': describeError(e)},
        );
      }
    }
    final inMemory = <Track>[
      ?ref.read(nowPlayingProvider),
      ...ref.read(playQueueProvider),
    ];
    if (identity != null && identity.isNotEmpty) {
      for (final item in inMemory) {
        if (item.identity == identity) return item;
        if (item.trackSources.any((s) => s.identity == identity)) return item;
      }
      try {
        final repo = await ref.read(trackLibraryRepositoryProvider.future);
        final id = repo.lookupIdentity(identity);
        if (id != null) {
          final loaded = await repo.loadTrack(id);
          if (loaded != null) return loaded;
        }
      } catch (_) {
        // 查库失败按未入库处理。
      }
    }
    for (final item in inMemory) {
      if (resolver.mediaKey(item) == cacheKey) return item;
    }
    return null;
  }

  /// 上一首 / 下一首。[auto] 表示由「播放完成」触发，需遵守播放模式。
  Future<void> skip({required bool next, bool auto = false}) async {
    final queue = ref.read(playQueueProvider.notifier);
    final items = ref.read(playQueueProvider);
    if (items.isEmpty) return;

    final mode = ref.read(playModeProvider);
    if (auto && mode == PlayMode.singleLoop) {
      await safePlay(items[queue.index]);
      return;
    }

    var nextIndex = next ? queue.index + 1 : queue.index - 1;
    if (nextIndex >= items.length) {
      // 顺序播放到末尾停止；否则回到开头
      if (mode == PlayMode.sequential && auto) {
        await _pauseActive();
        return;
      }
      nextIndex = 0;
    }
    if (nextIndex < 0) nextIndex = items.length - 1;

    queue.jumpTo(nextIndex);
    await safePlay(items[nextIndex], auto: auto);
  }

  /// 安全播放：失败提示已在内部给出，异常不外抛。
  Future<void> safePlay(Track item, {bool auto = false}) async {
    try {
      await playItem(item, auto: auto);
    } catch (_) {
      // 失败提示已在 playItem 内给出，这里只负责不让异常继续外抛。
    }
  }

  /// 从列表的某一首开始播放：替换队列并定位。
  Future<void> playFromList(List<Track> items, int index) =>
      _queue.playFromList(items, index);

  /// 播放全部：替换队列并从第一首开始。
  Future<void> playAll(List<Track> items) => _queue.playAll(items);

  /// 随机播放：打乱后从第一首开始。
  Future<void> shufflePlay(List<Track> items) => _queue.shufflePlay(items);

  /// 加入队列末尾（不打断当前播放）。
  void enqueue(List<Track> items) => _queue.enqueue(items);

  /// 设为下一首播放。
  void playNext(List<Track> items) => _queue.playNext(items);

  /// 切换当前曲目的播放来源并重新播放。
  Future<bool> switchSource(Track item, String identity) async {
    if (item.trackSources.length < 2) return false;
    if (item.identity == identity) return false;

    final trackId = item.id;
    if (trackId == null) return _switchInMemorySource(item, identity);

    final repo = await ref.read(trackLibraryRepositoryProvider.future);
    final changed = await repo.selectSource(trackId, identity);
    if (!changed) return false;

    final updated = await repo.loadTrack(trackId);
    if (updated == null) return false;

    final previousSource = item.primarySource;
    final nextSource = updated.primarySource;
    // 新旧来源的缓存键必须分别失效：共用旧键会继续命中已经过期的地址。
    for (final source in [previousSource, nextSource]) {
      if (source == null) continue;
      final key = resolver.mediaKey(item, null, source);
      _links?.remove(key);
      await proxy?.evictAudio(key);
    }

    // 用更新后的曲目对象重播；队列里的引用会在下一轮刷新时同步。
    ref.read(nowPlayingProvider.notifier).set(updated);
    await safePlay(updated);
    AppLogger.instance.info(
      LogModule.playback,
      '已切换播放来源',
      fields: {
        ...trackFields(updated),
        'from': previousSource?.identity ?? '',
        'to': identity,
      },
    );
    return true;
  }

  /// 未入库曲目（如聚合搜索结果）切换来源：直接在内存里重排来源并重播。
  ///
  /// 入库曲目走 [switchSource] 的持久化分支；未入库曲目没有媒体库 id，
  /// 无法写 `track_sources.priority`，但同一份 `trackSources` 已经在队列 /
  /// 当前曲目里，重排后直接重播即可。播放入库时会把全部来源一并写入库。
  Future<bool> _switchInMemorySource(Track item, String identity) async {
    final target = item.trackSources
        .where((s) => s.identity == identity)
        .firstOrNull;
    if (target == null) return false;
    // 本地音乐库与文件源不是「另一个音源」，不能拿来切换首选来源。
    if (target.isFileSource || target.pluginId == kLocalPluginId) return false;

    final updated = item.copyWith(
      trackSources: List.unmodifiable([
        target,
        for (final source in item.trackSources)
          if (source.identity != identity) source,
      ]),
    );
    final previousSource = item.primarySource;
    // 新旧来源的缓存键必须分别失效：共用旧键会继续命中已经过期的地址。
    for (final source in [previousSource, target]) {
      if (source == null) continue;
      final key = resolver.mediaKey(item, null, source);
      _links?.remove(key);
      await proxy?.evictAudio(key);
    }

    final oldIdentity = item.identity;
    ref
        .read(playQueueProvider.notifier)
        .replaceWhere(
          (queued) => queued.id == null && queued.identity == oldIdentity,
          (_) => updated,
        );
    ref.read(nowPlayingProvider.notifier).set(updated);
    await safePlay(updated);
    AppLogger.instance.info(
      LogModule.playback,
      '已切换播放来源',
      fields: {
        ...trackFields(updated),
        'from': previousSource?.identity ?? '',
        'to': identity,
      },
    );
    return true;
  }

  /// 手动刷新当前曲目的播放链接：丢弃缓存，强制重新向音源取链。
  ///
  /// 适用场景：链接过期 / 卡顿 / 换音源后想重新解析。会保留队列与当前曲目，
  /// 从当前进度继续（取链成功后 seek 回原位置；失败则回到开头）。
  /// 返回 true 表示刷新成功。
  Future<bool> refreshCurrent() async {
    final item = ref.read(nowPlayingProvider);
    if (item == null) return false;

    final position = host.position;
    final cacheKey = resolver.mediaKey(item);
    // 先淘汰可能已失效的缓存链接，确保真正重新请求音源。
    _links?.remove(cacheKey);

    final session = _session.start(item);
    ref.read(playbackStageProvider.notifier).set(PlaybackStage.resolving);

    try {
      // 刷新与正常播放走同一条路径，只是强制刷新链接缓存；位置在 open 后
      // 通过 expectSeekTo 抑制回退并 seek 回原处。
      final willResume = position > Duration.zero;
      if (willResume) host.expectSeekTo(position);
      final opened = await _openResolved(
        item,
        session,
        forceRefresh: true,
        auto: false,
        trace: AppLogger.instance.currentTrace,
      );
      if (_session.isStale(session.generation)) return false;
      if (!opened) {
        host.clearSeekExpectation();
        return false;
      }
      // 尽量回到刷新前的位置；接近结尾则从头开始。
      final total = item.duration;
      if (willResume &&
          total != null &&
          position < total - const Duration(seconds: 2)) {
        await _seekActive(position);
      } else if (willResume) {
        // 接近结尾：确实要从头开始，解除抑制让位置正常发布。
        host.clearSeekExpectation();
      }
      ref.read(playbackStageProvider.notifier).reset();
      _toast('已刷新播放链接');
      return true;
    } catch (e) {
      if (_session.isStale(session.generation)) return false;
      host.clearSeekExpectation();
      // 手动刷新不是自动连播，不计入连续失败。
      _recovery.reportPlayFailure(item, '$e');
      return false;
    }
  }

  /// 预取队列里下一首的播放源（静默，不改队列、不发声）。
  Future<void> prefetchNext() async {
    final items = ref.read(playQueueProvider);
    if (items.length < 2) return;
    final mode = ref.read(playModeProvider);
    if (mode == PlayMode.singleLoop) return;
    var next = ref.read(playQueueProvider.notifier).index + 1;
    if (next >= items.length) {
      if (mode == PlayMode.sequential) return;
      next = 0;
    }
    final item = items[next];
    final proxy = this.proxy;
    if (proxy == null) return;
    try {
      // 只需登记：切歌时播放器请求那条虚拟地址，代理自己决定用本地缓存、
      // 链接缓存还是现取链——预取与正式播放走同一条路径。
      if (_planner.canProxyTrack(item)) {
        proxy.registerTrack(
          resolver.mediaKey(item),
          item: item,
          quality: ref.read(audioQualityProvider).musicFreeValue,
        );
      }
      if (item.artwork.isNotEmpty) await proxy.prefetchCover(item.artwork);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '预取下一首失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 远端投送
  // ---------------------------------------------------------------------------

  /// 投送当前曲目到远端设备（如 DLNA 渲染器）。
  ///
  /// 投送前先停掉本地引擎，保证同一时间只有一个活动目标。地址构造、LAN
  /// 监听与渲染器控制由装配层注入的工厂/规划器负责（`features/playback`
  /// 不依赖 `features/dlna`）。返回 true 表示已成功投送。
  Future<bool> castToRemote(String targetKey, {Track? item}) async {
    final factory = remoteTargetFactory;
    final planner = remoteMediaPlanner;
    if (factory == null || planner == null) return false;
    final current = item ?? ref.read(nowPlayingProvider);
    if (current == null) return false;

    final generation = ++_remoteGeneration;
    await _detachRemote(stopRemote: true);
    await host.stop();
    if (generation != _remoteGeneration) return false;

    // 投送地址必须走局域网监听：先开启 LAN，规划器才能拿到局域网前缀。
    final proxyPort = proxy;
    if (proxyPort != null) {
      final lanBase = await proxyPort.enableLan();
      if (lanBase == null) return false;
    }
    if (generation != _remoteGeneration) return false;

    final media = await planner(current, proxy);
    if (media == null) {
      if (proxyPort != null) await proxyPort.disableLan();
      return false;
    }
    if (generation != _remoteGeneration) return false;

    final target = await factory(targetKey);
    if (target == null) {
      if (proxyPort != null) await proxyPort.disableLan();
      return false;
    }
    if (generation != _remoteGeneration) {
      await target.dispose();
      if (proxyPort != null) await proxyPort.disableLan();
      return false;
    }
    try {
      await target.open(media);
    } catch (e) {
      await target.dispose();
      if (proxyPort != null) await proxyPort.disableLan();
      AppLogger.instance.error(
        LogModule.playback,
        '投送远端失败',
        fields: {'target': targetKey, 'kind': describeError(e)},
        exception: e,
      );
      return false;
    }
    _attachRemote(target);
    onRemoteTargetChanged?.call(target);
    ref.read(nowPlayingProvider.notifier).set(current);
    ref.read(playbackStageProvider.notifier).reset();
    _recovery.onPlaybackSucceeded();
    _handledResolveFailureKey = null;
    AppLogger.instance.info(
      LogModule.playback,
      '已投送到远端设备',
      fields: {...trackFields(current), 'target': target.displayName},
    );
    return true;
  }

  /// 停止远端投送，切回本地引擎。
  Future<void> stopRemoteCast() async {
    _remoteGeneration++;
    await _detachRemote(stopRemote: true);
    final proxyPort = proxy;
    if (proxyPort != null && proxyPort.lanListening) {
      await proxyPort.disableLan();
    }
    onRemoteTargetChanged?.call(null);
    if (ref.read(playbackIntentProvider) != null) {
      ref.read(playbackIntentProvider.notifier).clear();
    }
    ref.read(playbackStageProvider.notifier).reset();
    _toast('已停止投送');
  }

  /// 远端目标完成事件 → 自动切歌（与本地完成事件共用同一套规则）。
  void _onRemoteCompleted(PlaybackCompleted event) {
    if (_activeTarget == null) return;
    onPlaybackCompleted(event);
  }

  /// 远端位置推进事件 → 阶段复位与统计。
  void _onRemoteAdvanced() {
    if (_activeTarget == null) return;
    onPlaybackAdvanced();
  }

  void _attachRemote(PlaybackTarget target) {
    _activeTarget = target;
    _remoteSubs.add(target.completedStream.listen(_onRemoteCompleted));
    _remoteSubs.add(target.advancedStream.listen((_) => _onRemoteAdvanced()));
  }

  Future<void> _detachRemote({required bool stopRemote}) async {
    final target = _activeTarget;
    _activeTarget = null;
    final subs = List<StreamSubscription<Object?>>.of(_remoteSubs);
    _remoteSubs.clear();
    for (final sub in subs) {
      await sub.cancel();
    }
    if (target == null) return;
    if (stopRemote) {
      try {
        await target.stop();
      } catch (_) {
        // 设备离线时停止失败不阻塞切回本地。
      }
    }
    try {
      await target.dispose();
    } catch (_) {
      // 释放失败忽略。
    }
  }

  int _remoteGeneration = 0;

  /// 系统媒体控制（通知栏 / 锁屏 / 媒体键）触发播放/暂停时调用。
  ///
  /// 投送远端时本地引擎已停止，必须把命令转发给远端目标并返回 true；
  /// 未投送时返回 false，由本地引擎按原路径处理。
  Future<bool> handleSystemTransport(bool play) async {
    final remote = _activeTarget;
    if (remote == null) return false;
    if (play) {
      await remote.play();
    } else {
      await remote.pause();
    }
    return true;
  }

  Future<void> _pauseActive() async {
    final remote = _activeTarget;
    if (remote != null) {
      await remote.pause();
      return;
    }
    await host.pause();
  }

  Future<void> _seekActive(Duration position) async {
    final remote = _activeTarget;
    if (remote != null) {
      await remote.seek(position);
      return;
    }
    await host.seek(position);
  }

  // ---------------------------------------------------------------------------
  // 代理回调
  // ---------------------------------------------------------------------------

  /// 代理需要取链时调用：复用 [SourceResolver]，把进度回报给代理。
  Future<ProxiedSource?> resolveForProxy(
    Track item,
    String quality, {
    required void Function(MediaResolveProgress progress) onProgress,
  }) async {
    final repo = await ref.read(pluginRepositoryProvider.future);
    try {
      final ownerId = item.pluginId;
      final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
      final source = await resolver.resolve(
        repo,
        item,
        // 代理登记时带来的档位（播放偏好或显式下载指定档位）。
        quality: AudioQuality.fromMusicFreeValue(quality),
        onPlugin: (name, index, total) => onProgress(
          ResolvingProgress(pluginName: name, index: index, total: total),
        ),
      );
      return ProxiedSource(
        source.url,
        source.headers,
        owner?.disableLinkCache != true,
        source.quality,
      );
    } catch (e) {
      AppLogger.instance.error(
        LogModule.resolve,
        '代理取链最终失败',
        fields: {...trackFields(item), 'kind': describeError(e)},
        exception: e,
      );
      // 不吞掉原始错误：交给代理记录，待「播放器实际发起流请求」那条
      // 路径失败时随进度回传；预取失败不会走到上报路径，避免误提示/误停播。
      rethrow;
    }
  }

  /// 当前播放尝试中已处理过的取链失败键，避免重复失败进度触发两次失败处理。
  String? _handledResolveFailureKey;

  /// 代理上报取链进度 → 转成播放阶段文案。
  ///
  /// 普通进度只采纳「当前曲目、且本次取链尚未结束」的上报：切歌后上一首
  /// 的代理请求仍可能继续跑，播放成功后代理也可能因并发的 Range 请求迟到
  /// 上报。若照单全收，已经出声的歌会再弹一遍换源文案，刷新按钮也会一直转圈。
  ///
  /// 失败进度例外：open 返回后阶段会复位空闲，但播放器实际请求的流取链
  /// 失败仍是本次播放的确定失败，必须进入统一的失败分类路径；预取失败
  /// 不会上报失败进度，因此不会误触发失败提示或停播。
  void reportResolveProgress(String cacheKey, MediaResolveProgress progress) {
    final item = ref.read(nowPlayingProvider);
    if (item == null) return;
    if (resolver.mediaKey(item) != cacheKey) return;

    if (progress is ResolveFailedProgress) {
      if (_handledResolveFailureKey == cacheKey) return;
      _handledResolveFailureKey = cacheKey;
      final error = progress.error;
      // 代理已经计过连续失败数，这里不重复计数。
      _recovery.reportPlayFailure(
        item,
        error == null ? '无法获取有效的播放链接' : '$error',
        auto: progress.auto,
        error: error,
      );
      return;
    }

    final stages = ref.read(playbackStageProvider.notifier);
    if (!stages.acceptProgress()) return;
    switch (progress) {
      case CacheFileProgress():
        stages.set(PlaybackStage.cacheFile);
      case CacheLinkProgress():
        stages.set(PlaybackStage.cacheLink);
      case LinkExpiredProgress():
        stages.set(PlaybackStage.linkExpired);
      case ResolvingProgress(:final pluginName, :final index, :final total):
        if (pluginName == null) {
          stages.set(PlaybackStage.resolving);
        } else {
          stages.set(
            FallbackStage(
              pluginName: pluginName,
              index: index ?? 1,
              total: total ?? 1,
            ),
          );
        }
      case ResolveFailedProgress():
        break;
    }
  }

  /// 代理发现播放链接已过期：淘汰缓存，让播放器重新请求（代理会重新取链）。
  void handleLinkExpired(String? cacheKey, String cacheId) {
    final item = ref.read(nowPlayingProvider);
    if (item == null) return;
    final currentKey = resolver.mediaKey(item);
    // streamUrl 路径没有 cacheKey，只能退回到「仅当确实是当前曲目时才处理」。
    final key = cacheKey ?? currentKey;
    if (key != currentKey) return;
    _links?.remove(key);
    ref.read(playbackStageProvider.notifier).set(PlaybackStage.linkExpired);
    AppLogger.instance.warn(
      LogModule.proxy,
      '播放链接已过期，淘汰缓存后重新取链',
      fields: {'cacheId': cacheId, ...trackFields(item)},
    );
  }

  /// 引擎确认本曲真的出声了（位置从 0 推进到非零）。
  ///
  /// 仅用于重置播放阶段与上报播放统计；取链失败计数完全在代理层。
  void onPlaybackAdvanced() {
    final item = ref.read(nowPlayingProvider);
    if (item == null) return;
    ref.read(playbackStageProvider.notifier).reset();
    // 位置真的推进了才向来源插件上报播放（可选能力，失败静默）。
    unawaited(_reportPlay(item));
  }

  /// 播放完成（引擎事件或位置兜底）：先判「是否真的播完」，再决定切歌。
  void onPlaybackCompleted(PlaybackCompleted event) {
    final item = ref.read(nowPlayingProvider);
    if (item != null && event.looksTruncated) {
      AppLogger.instance.warn(
        LogModule.playback,
        '播放提前结束，按流中断处理',
        fields: {
          ...trackFields(item),
          'position': event.position.toString(),
          'duration': event.duration.toString(),
          'ratio': event.playedRatio?.toStringAsFixed(2) ?? '未知',
          'viaFallback': '${event.viaFallback}',
        },
      );
      // 截断流可能已按「收满声明长度」被归档成正式缓存，按 cacheKey 清掉
      // 这份缓存，避免下次播放直接命中坏文件；用事件所属曲目的键定位，
      // 旧曲迟到的完成事件不会误删新曲。
      unawaited(proxy?.evictAudio(resolver.mediaKey(item)));
      // 不进自动连播：交给失败恢复换链重试，并保留「这首没播完」的事实。
      _recovery.reportPlayFailure(
        item,
        '播放流提前结束（${_percent(event.playedRatio)}）',
        auto: true,
      );
      return;
    }
    // 正常播完：先看睡眠定时器是否在等「播完当前曲」。
    // 放在切歌之前：消费后应停在这里，而不是又开下一首。
    if (ref.read(sleepTimerProvider.notifier).consumeEndOfTrackWait()) {
      AppLogger.instance.info(
        LogModule.playback,
        '睡眠定时器：当前曲已播完，暂停',
        fields: item == null ? const {} : trackFields(item),
      );
      return;
    }
    unawaited(skip(next: true, auto: true));
  }

  /// 代理报「连续取链失败已达上限」后停止播放。
  void onResolveFailuresExhausted(int limit) =>
      _recovery.onResolveFailuresExhausted(limit);

  /// 归档服务把本地来源写回数据库后回调：同步内存中的队列与当前曲目。
  void syncLocalSource(String cacheKey, Track updated) {
    final trackId = updated.id;
    final identity = updated.identity;
    if (trackId == null || identity.isEmpty) return;
    bool matches(Track item) =>
        item.id == trackId || (item.id == null && item.identity == identity);

    ref.read(playQueueProvider.notifier).replaceWhere(matches, (_) => updated);
    final current = ref.read(nowPlayingProvider);
    if (current != null && matches(current)) {
      ref.read(nowPlayingProvider.notifier).set(updated);
    }
  }

  /// 释放定时器与订阅。
  void dispose() {
    _recovery.dispose();
    final subs = List<StreamSubscription<Object?>>.of(_remoteSubs);
    _remoteSubs.clear();
    for (final sub in subs) {
      unawaited(sub.cancel());
    }
    final target = _activeTarget;
    _activeTarget = null;
    if (target != null) unawaited(target.dispose());
  }

  // ---------------------------------------------------------------------------
  // 播放主流程（合并 playItem 与 refreshCurrent）
  // ---------------------------------------------------------------------------

  /// 播放流程主体。
  ///
  /// 四选一地址构造后统一走 [_openResolved]，成功收尾只写一份。
  Future<void> _playItemBody(PlaybackSession session, {String? trace}) async {
    final item = session.item;
    final auto = session.auto;
    final generation = session.generation;
    // 新的一次播放尝试：允许重新处理本曲的取链失败。
    _handledResolveFailureKey = null;
    // 点击即切换图标：取链还没开始就把 UI 先置为「播放中」，避免不跟手。
    ref.read(playbackIntentProvider.notifier).setOptimistic(true);
    // 打开进度通道：代理第一条进度（命中缓存 / 开始取链）要能进来，
    // 而 reportResolveProgress 只在忙碌态才采纳。preparing 不显示文案，
    // 真正的文案由代理回报——这里只是「本轮已开始」的占位，不是编状态。
    ref.read(playbackStageProvider.notifier).set(PlaybackStage.preparing);

    // 仓库初始化失败（目录不可写等）时不能把 UI 留在「加载中 + 乐观播放态」。
    final PluginRepository repo;
    try {
      repo = await ref.read(pluginRepositoryProvider.future);
    } catch (e) {
      if (_session.isStale(generation)) return;
      _recovery.markPlaybackFailed();
      _toast('播放失败: ${item.title}（插件仓库不可用）', isError: true);
      AppLogger.instance.error(
        LogModule.playback,
        '插件仓库初始化失败，放弃本次播放',
        fields: {...trackFields(item), 'kind': describeError(e)},
        exception: e,
      );
      return;
    }
    if (_session.isStale(generation)) return;

    // 换到新曲：先把当前曲目推给 UI（封面/歌词/歌名立即跟着切换）。
    ref.read(nowPlayingProvider.notifier).set(item);
    // 播放入库：未关联媒体库的曲目异步入库并回写队列/当前曲目。
    if (item.id == null) {
      unawaited(_linkCurrentToLibrary(item, generation));
    }
    // 同步通知栏的队列位置（高亮当前曲）。
    host.updateQueueIndex(ref.read(playQueueProvider.notifier).index);

    await _resolveAndOpen(
      item,
      session,
      repo: repo,
      forceRefresh: false,
      auto: auto,
      trace: trace,
    );
  }

  /// 选择来源并把地址交给播放目标。
  ///
  /// 返回 true 表示已成功发起播放（或已在刷新路径中完成）；false 表示失败。
  /// 正常播放路径与刷新路径共用，差别只在 [forceRefresh]。
  Future<bool> _openResolved(
    Track item,
    PlaybackSession session, {
    required bool forceRefresh,
    required bool auto,
    String? trace,
  }) async {
    final repo = await ref.read(pluginRepositoryProvider.future);
    return _resolveAndOpen(
      item,
      session,
      repo: repo,
      forceRefresh: forceRefresh,
      auto: auto,
      trace: trace,
    );
  }

  Future<bool> _resolveAndOpen(
    Track item,
    PlaybackSession session, {
    required PluginRepository repo,
    required bool forceRefresh,
    required bool auto,
    String? trace,
  }) async {
    final generation = session.generation;
    final cacheKey = resolver.mediaKey(item);
    final proxy = this.proxy;

    // 1. 本地音乐库来源优先：曲目已归档过，直接让代理提供本地文件的 HTTP
    // 地址。本地文件缺失（被用户删了/移动了）时退回常规流程。
    final localUrl = _planner.localSourceUrl(item, proxy);
    if (localUrl != null) {
      if (_session.isStale(generation)) return false;
      return _finishOpen(
        item,
        session,
        ResolvedSource(localUrl),
        auto: auto,
        trace: trace,
        successMessage: '已发起播放（本地音乐库）',
        onOpened: () {},
      );
    }

    // 2. 文件源来源（本地目录 / SMB / WebDAV / NFS / SFTP）：不向插件取链，
    // 直接由代理按 `FileSource.openRead` 转发 Range 流。文件源不可达时继续
    // 走下面的插件来源兜底——一首歌可能有多个来源。
    final fileSource = _planner.fileSourceResolved(item, proxy);
    if (fileSource != null) {
      if (_session.isStale(generation)) return false;
      return _finishOpen(
        item,
        session,
        fileSource,
        auto: auto,
        trace: trace,
        successMessage: '已发起播放（文件源）',
        onOpened: () {},
      );
    }

    // 3. 代理可用时：只登记曲目、把虚拟地址交给播放器。
    // 「本地文件 → 链接缓存 → 取链 → 兜底」全部由代理在该请求内完成。
    if (proxy != null && _planner.canProxyTrack(item)) {
      final url = proxy.registerTrack(
        cacheKey,
        item: item,
        quality: ref.read(audioQualityProvider).musicFreeValue,
        // 连续失败计数在代理里做，它得知道这次是不是自动连播。
        auto: auto,
      );
      // 预热取链：**不 await**。它只是提前告诉代理「这首可能要播」。
      unawaited(proxy.prefetchAudio(cacheKey));
      if (_session.isStale(generation)) return false;
      return _finishOpen(
        item,
        session,
        ResolvedSource(url),
        auto: auto,
        trace: trace,
        successMessage: '已发起播放',
        onOpened: () {
          if (item.artwork.isNotEmpty) {
            unawaited(proxy.prefetchCover(item.artwork));
          }
        },
      );
    }

    // 4. 代理未启动（启动失败）：回退到「先取链再直连」的老路径。
    void reportStage(PlaybackStage stage) {
      if (_session.isStale(generation)) return;
      ref.read(playbackStageProvider.notifier).set(stage);
    }

    ResolvedSource source;
    try {
      source = await resolver.resolve(
        repo,
        item,
        forceRefresh: forceRefresh,
        onStage: reportStage,
      );
    } catch (e) {
      if (_session.isStale(generation)) return false;
      _links?.remove(cacheKey);
      try {
        source = await resolver.resolve(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
      } catch (e2) {
        if (_session.isStale(generation)) return false;
        _recovery.markPlaybackFailed();
        AppLogger.instance.error(
          LogModule.resolve,
          '强制刷新后仍取链失败，放弃本次播放',
          fields: {
            ...trackFields(item),
            'plugin': item.pluginId ?? '未知',
            'kind': describeError(e2),
          },
          exception: e2,
          trace: trace,
        );
        _toast('播放失败: ${item.title}（$e2）', isError: true);
        return false;
      }
    }
    if (_session.isStale(generation)) return false;

    return _finishOpen(
      item,
      session,
      source,
      auto: auto,
      trace: trace,
      successMessage: '已发起播放',
      onOpened: () {},
    );
  }

  /// 打开媒体并统一收尾：成功复位阶段/清恢复状态/预取下一首，失败交恢复控制器。
  Future<bool> _finishOpen(
    Track item,
    PlaybackSession session,
    ResolvedSource source, {
    required bool auto,
    String? trace,
    required String successMessage,
    required void Function() onOpened,
  }) async {
    final generation = session.generation;
    try {
      await _openSource(item, source);
      if (_session.isStale(generation)) return false;
      ref.read(playbackStageProvider.notifier).reset();
      _recovery.onPlaybackSucceeded();
      _handledResolveFailureKey = null;
      AppLogger.instance.info(
        LogModule.playback,
        successMessage,
        fields: {...trackFields(item)},
        trace: trace,
      );
      onOpened();
      unawaited(prefetchNext());
      return true;
    } catch (e) {
      if (_session.isStale(generation)) return false;
      _recovery.reportPlayFailure(item, '$e', auto: auto);
      return false;
    }
  }

  /// 用已解析出的地址打开播放目标（含本地代理登记与封面地址改写）。
  Future<void> _openSource(Track item, ResolvedSource source) async {
    final media = _planner.buildMedia(item, source, proxy);
    final remote = _activeTarget;
    if (remote != null) {
      await remote.open(media);
      return;
    }
    await host.open(
      media.url,
      headers: media.headers,
      start: media.start,
      end: media.end,
      meta: media.toMeta(),
    );
  }

  /// 播放时把未入库曲目关联到媒体库，并回写队列与当前曲目。
  Future<void> _linkCurrentToLibrary(Track item, int generation) async {
    try {
      final repo = await ref.read(trackLibraryRepositoryProvider.future);
      final saved = await QueueLibraryLinker(repo).ensureSaved(item);
      if (saved == null) return;
      if (_session.isStale(generation)) return;
      // 回写队列中的同一首曲目。
      ref
          .read(playQueueProvider.notifier)
          .replaceWhere(
            (queued) => queued.id == null && queued.identity == item.identity,
            (_) => saved,
          );
      // 回写当前曲目（用户已切歌则不覆盖）。
      final current = ref.read(nowPlayingProvider);
      if (current != null &&
          current.id == null &&
          current.identity == item.identity) {
        ref.read(nowPlayingProvider.notifier).set(saved);
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '播放曲目入库失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 把「真正开始播放」通知给来源插件，用于平台侧的最近收听/播放历史。
  Future<void> _reportPlay(Track item) async {
    // 本地音乐库来源没有对应的真实插件，跳过。
    final pluginId = item.pluginId ?? '';
    if (pluginId.isEmpty || pluginId == kLocalPluginId) return;
    try {
      final repo = await ref.read(pluginRepositoryProvider.future);
      final plugin = repo.plugins.where((p) => p.id == pluginId).firstOrNull;
      if (plugin == null || !plugin.isPm) return;
      final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
      await rt.reportPlay(item);
    } catch (_) {
      // 上报是尽力而为，不影响播放。
    }
  }

  /// 日志用的曲目字段：音源、歌名、歌手、曲目 id。
  Map<String, String> trackFields(Track? item) => resolver.trackFields(item);

  /// 播放器 / 队列比较用的稳定键：来源 identity，无来源时退回标题。
  static String _playerKeyOf(Track item) {
    final identity = item.identity;
    if (identity.isNotEmpty) return identity;
    return '${item.pluginId ?? ''}:${item.id ?? item.title}';
  }

  static String _percent(double? ratio) =>
      ratio == null ? '未知进度' : '${(ratio * 100).round()}%';

  void _toast(String message, {bool isError = false}) {
    // 底部有播放胶囊，提示统一走顶部浮层。
    // 无 UI 宿主（单测 / 后台任务）时 toastification 没有 overlay，提示失败
    // 不能反过来把播放流程判成失败，这里吞掉并记 debug。
    try {
      if (isError) {
        TopToast.error(message);
      } else {
        TopToast.info(message);
      }
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '提示浮层不可用，忽略本次提示',
        fields: {'message': message, 'kind': describeError(e)},
      );
    }
  }

  /// 当前活动目标（供 UI / 测试读取）。
  PlaybackTarget? get activeTarget => _activeTarget;
}
