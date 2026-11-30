import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show consolidateHttpClientResponseBytes;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/domain/fallback_chain.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/domain/source_keys.dart';
import '../../plugins/domain/track_origin.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/runtime/plugin_worker.dart' show PluginCallException;
import '../../search/presentation/search_providers.dart';
import '../data/audio_player_service.dart';
import '../data/media_proxy_server.dart';
import '../domain/direct_source.dart';
import '../domain/lyric_fields.dart';
import '../domain/play_mode.dart';
import '../presentation/playback_providers.dart';
import '../../../shared/widgets/top_toast.dart';

/// 一次「解析结果」：可播放地址 + 底层需要的请求头（防盗链 Referer/UA 等）。
class ResolvedSource {
  const ResolvedSource(this.url, [this.headers, this.userAgent, this.quality]);

  final String url;
  final Map<String, String>? headers;

  /// 插件显式指定的 UA（优先于 headers 里的 user-agent）。
  final String? userAgent;

  /// 插件回填的实际音质；未声明时为 null。
  final String? quality;
}

/// 一次歌词结果：原文 + 可选翻译（两者都是带时间戳的 LRC）。
class LyricResult {
  const LyricResult(this.raw, {this.translation});

  final String raw;
  final String? translation;
}

class PlayerActions {
  PlayerActions(this._ref);

  final Ref _ref;

  /// 搜索代次：只接受最后一次搜索的结果，避免旧请求晚到覆盖新结果。
  int _searchGeneration = 0;

  Future<void> search(
    PluginRecord plugin,
    String query, {
    int page = 1,
    String type = 'music',
  }) async {
    final generation = ++_searchGeneration;
    final results = _ref.read(searchResultsProvider.notifier);
    // 第一页显示 loading，加载更多时保留旧结果、追加展示。
    if (page <= 1) {
      results.set(const AsyncValue.loading());
    }
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      final result = await rt.search(query, page: page, type: type);
      // 期间又发起了新的搜索，丢弃这次结果。
      if (generation != _searchGeneration) return;
      final data = (result['data'] as List).cast<dynamic>();
      final mapped = _dedupeTracks([
        for (final e in data)
          // 曲目与歌词条目本身就是可播放的单曲，走完整来源标记（含音源 key）；
          // 歌单 / 专辑 / 歌手只标记平台与插件（官方对所有类型都写 platform）。
          type == 'music' || type == 'lyric'
              ? tagTrackOrigin(Map<String, dynamic>.from(e as Map), plugin)
              : tagItemOrigin(Map<String, dynamic>.from(e as Map), plugin),
      ]);
      // 记录是否还有下一页，供「加载更多」判断。
      _searchHasMore = result['isEnd'] != true && mapped.isNotEmpty;
      if (page <= 1) {
        results.set(AsyncValue.data(mapped));
      } else {
        final prev = _ref.read(searchResultsProvider).value ?? const [];
        results.set(AsyncValue.data([...prev, ...mapped]));
      }
    } catch (e, st) {
      if (generation != _searchGeneration) return;
      if (page <= 1) {
        results.set(AsyncValue.error(e, st));
      } else {
        _searchHasMore = false;
        _toast('加载更多失败: $e');
      }
    }
  }

  /// 上一次搜索是否还有更多结果（控制「加载更多」按钮显隐）。
  bool _searchHasMore = false;
  bool get searchHasMore => _searchHasMore;

  /// 同一次返回内按 identity 去重；只有 PM v1 条目带 `_identity`。
  static List<Map<String, dynamic>> _dedupeTracks(
    List<Map<String, dynamic>> items,
  ) {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final item in items) {
      final identity = item['_identity'];
      if (identity is String && identity.isNotEmpty && !seen.add(identity)) {
        continue;
      }
      out.add(item);
    }
    return out;
  }

  /// 播放代次：每次发起播放 +1。
  ///
  /// 取链、打开都是异步的；快速连点/自动切歌时，旧请求晚到会覆盖新曲目。
  /// 每次 await 之后比对代次，过期请求直接丢弃。
  int _playGeneration = 0;

  /// 解析并播放一首歌（不改变队列）。
  ///
  /// [auto] 为 true 表示这是「顺序播放自动切下一首」触发的：只有这种场景
  /// 才会累计连续失败数并在达到上限时停止，用户手动点播不受影响。
  Future<void> playItem(Map<String, dynamic> item, {bool auto = false}) async {
    // 同步自增，保证「后点的歌」代次更高（不能放在 await 之后）。
    final generation = ++_playGeneration;
    // 开启一条播放链路：从点歌到出声的所有日志都带同一个 trace，
    // 用户反馈「这首播不了」时，日志页点一下 trace 就能看到完整过程。
    final trace = AppLogger.instance.beginTrace(auto ? 'auto' : 'play');
    AppLogger.instance.info(
      LogModule.playback,
      auto ? '自动切歌' : '开始播放',
      fields: {
        'track': _trackLabel(item),
        'plugin': '${item['_pluginId'] ?? '未知'}',
        'quality': _ref.read(audioQualityProvider).musicFreeValue,
      },
      trace: trace,
    );
    // 点击即切换图标：取链还没开始就把 UI 先置为「播放中」，避免不跟手。
    _ref.read(playbackIntentProvider.notifier).setOptimistic(true);
    // 先显示「加载缓存」：代理会优先查本地文件，命中则这一句就是全部过程。
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.loadingCache);
    final repo = await _ref.read(pluginRepositoryProvider.future);
    if (generation != _playGeneration) return;
    final player = _ref.read(audioPlayerProvider);
    _ref.read(nowPlayingProvider.notifier).set(item);
    // 同步通知栏的队列位置（高亮当前曲）。
    player.updateQueueIndex(_ref.read(playQueueProvider.notifier).index);

    final cacheKey = _mediaKey(item);
    final proxy = MediaProxyServer.instance;

    // 代理可用时：只登记曲目、把虚拟地址交给播放器。
    // 「本地文件 → 链接缓存 → 取链 → 兜底」全部由代理在该请求内完成，
    // 播放器拿到的永远是一条本地地址，因此重播、预取都只需这一条路径。
    if (proxy != null && _canProxyTrack(item)) {
      final url = proxy.registerTrack(
        cacheKey,
        item: item,
        quality: _ref.read(audioQualityProvider).musicFreeValue,
      );
      // 先让代理把「查缓存 → 查链接 → 取链」做完，再交给播放器。
      //
      // 播放器打开网络流有自己的超时：若把取链放进它那次请求里现场等，
      // 慢音源（聚合后端要依次试几十个上游）必然超时，表现为「首播一定失败、
      // 切走再回来又能播」——因为上次没等到的那次解析其实已经写好链接缓存了。
      // 预解析成功后再 open，代理能立刻回包，首播与重播走同一条路。
      // 超时/失败时**不要**判死：预解析在后台仍可能成功并写好链接缓存，
      // 播放器收到的那条虚拟地址届时就能正常回包，所以继续尝试打开。
      var prepared = false;
      var timedOut = false;
      try {
        prepared = await proxy.prepareStream(cacheKey).timeout(_prepareTimeout);
      } on TimeoutException {
        timedOut = true;
        AppLogger.instance.warn(
          LogModule.resolve,
          '预解析超时，仍尝试打开',
          fields: {'track': _trackLabel(item), 'timeout': '${_prepareTimeout.inSeconds}s'},
        );
      } catch (e) {
        timedOut = true;
        AppLogger.instance.warn(
          LogModule.resolve,
          '预解析异常，仍尝试打开',
          fields: {'track': _trackLabel(item), 'kind': describeError(e)},
          exception: e,
        );
      }
      if (generation != _playGeneration) return;
      // 明确取链失败（不是超时）：别让播放器去等一条注定 404 的地址。
      if (!prepared && !timedOut) {
        _reportPlayFailure(item, '无法获取有效的播放链接');
        return;
      }
      try {
        await _openAndVerify(
          item,
          ResolvedSource(url),
          refetch: null,
        );
        if (generation != _playGeneration) return;
        _ref.read(playbackStageProvider.notifier).reset();
        _recordHistory(item);
        _consecutiveResolveFailures = 0;
        AppLogger.instance.info(
          LogModule.playback,
          '已开始播放',
          fields: {'track': _trackLabel(item)},
          trace: trace,
        );
        AppLogger.instance.endTrace(trace);
        unawaited(prefetchNext());
        final art = '${item['artwork'] ?? ''}';
        if (art.isNotEmpty) unawaited(proxy.prefetchCover(art));
        return;
      } catch (e) {
        if (generation != _playGeneration) return;
        // 本地缓存或链接失效：清掉后重放一次，代理会重新取链。
        MediaLinkCache.instance?.remove(cacheKey);
        await proxy.evictAudio(cacheKey);
        if (generation != _playGeneration) return;
        try {
          final retryUrl = proxy.registerTrack(
            cacheKey,
            item: item,
            quality: _ref.read(audioQualityProvider).musicFreeValue,
          );
          await _openSource(item, ResolvedSource(retryUrl));
          if (generation != _playGeneration) return;
          _ref.read(playbackStageProvider.notifier).reset();
          _recordHistory(item);
          unawaited(prefetchNext());
          return;
        } catch (e2) {
          if (generation != _playGeneration) return;
          _reportPlayFailure(item, '$e2');
          return;
        }
      }
    }

    // 代理未启动（启动失败）：回退到「先取链再直连」的老路径。
    void reportStage(PlaybackStage stage) {
      if (generation != _playGeneration) return;
      _ref.read(playbackStageProvider.notifier).set(stage);
    }

    ResolvedSource source;
    try {
      source = await _resolveUrl(repo, item, onStage: reportStage);
    } catch (e) {
      if (generation != _playGeneration) return;
      MediaLinkCache.instance?.remove(cacheKey);
      try {
        source = await _resolveUrl(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
      } catch (e2) {
        if (generation != _playGeneration) return;
        _markPlaybackFailed();
        AppLogger.instance.error(
          LogModule.resolve,
          '强制刷新后仍取链失败，放弃本次播放',
          fields: {
            'track': _trackLabel(item),
            'plugin': '${item['_pluginId'] ?? '未知'}',
            'kind': describeError(e2),
          },
          exception: e2,
          trace: trace,
        );
        _toast('播放失败: ${item['title'] ?? ''}（$e2）');
        if (auto) _onAutoPlayResolveFailed();
        return;
      }
    }
    if (generation != _playGeneration) return;

    try {
      await _openAndVerify(
        item,
        source,
        refetch: () =>
            _resolveUrl(repo, item, forceRefresh: true, onStage: reportStage),
      );
      if (generation != _playGeneration) return;
      _ref.read(playbackStageProvider.notifier).reset();
      _recordHistory(item);
      _consecutiveResolveFailures = 0;
      unawaited(prefetchNext());
    } catch (e) {
      if (generation != _playGeneration) return;
      MediaLinkCache.instance?.remove(cacheKey);
      await MediaProxyServer.instance?.evictAudio(cacheKey);
      if (generation != _playGeneration) return;
      try {
        final retry = await _resolveUrl(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
        if (generation != _playGeneration) return;
        await _openSource(item, retry);
        if (generation != _playGeneration) return;
        _ref.read(playbackStageProvider.notifier).reset();
        _recordHistory(item);
        unawaited(prefetchNext());
      } catch (e2) {
        if (generation != _playGeneration) return;
        _reportPlayFailure(item, '$e2');
      }
    }
  }

  /// 日志用的曲目标签：歌名 - 歌手。只保留能定位的信息，避免日志行过长。
  String _trackLabel(Map<String, dynamic> item) {
    final title = '${item['title'] ?? ''}'.trim();
    final artist = '${item['artist'] ?? ''}'.trim();
    if (title.isEmpty) return '未知曲目';
    return artist.isEmpty ? title : '$title - $artist';
  }

  /// 该曲目是否走本地代理（有插件 id 或音源 key 才能兜底解析）。
  bool _canProxyTrack(Map<String, dynamic> item) {
    final owner = '${item['_pluginId'] ?? ''}';
    return owner.isNotEmpty;
  }

  /// 播放前预解析的最长等待时间。
  ///
  /// 聚合插件会依次试多个上游，慢的时候要十几秒才能拿到链接；这里给足
  /// 60 秒，宁可让「换源：XXX」多转一会儿，也不要中途判死再让用户重试。
  /// 期间播放控件会显示进度，用户随时可以手动切歌。
  static const Duration _prepareTimeout = Duration(seconds: 60);

  /// 打开媒体并确认引擎真的拿到了它（时长已解析）。
  ///
  /// iOS 重启后首次 open 偶发「返回成功但 duration 恒为 0」，之后无论怎么
  /// 点播放都没声音也没时长。这里在 open 后短暂等待时长；拿不到就用强制
  /// 刷新重新取链再 open 一次，避免卡在坏状态。
  Future<void> _openAndVerify(
    Map<String, dynamic> item,
    ResolvedSource source, {
    Future<ResolvedSource> Function()? refetch,
  }) async {
    final player = _ref.read(audioPlayerProvider);
    await _openSource(item, source);
    // 引擎解析出时长即认为加载完成。
    if (await _waitForDuration(player, const Duration(milliseconds: 2500))) {
      return;
    }
    // 已经出声在播、只是容器时长没解析出来：不重开（会打断播放），
    // 交给 UI 侧用元信息时长兜底显示。
    if (player.playing) return;
    if (refetch == null) return;
    // 没时长且没在播：重新取链再 open 一次（部分网络流首次 open 偶发解析失败）。
    final retry = await refetch();
    await _openSource(item, retry);
    await _waitForDuration(player, const Duration(milliseconds: 1500));
  }

  /// 轮询等待引擎解析出时长（或被用户暂停），最多 [timeout]。
  Future<bool> _waitForDuration(
    AudioPlayerService player,
    Duration timeout,
  ) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (player.duration > Duration.zero) return true;
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    return player.duration > Duration.zero;
  }

  /// 用已解析出的地址打开播放器（含本地代理登记与封面地址改写）。
  Future<void> _openSource(
    Map<String, dynamic> item,
    ResolvedSource source,
  ) async {
    final player = _ref.read(audioPlayerProvider);
    final proxyServer = MediaProxyServer.instance;
    // 虚拟路径（127.0.0.1 的 /stream/ 地址）已经由代理托管，不能再套一层。
    final alreadyProxied =
        proxyServer != null && source.url.startsWith(proxyServer.baseUrl);
    final proxy = (!alreadyProxied && _canProxy(source.url))
        ? proxyServer
        : null;
    // 有本地服务就让播放器只连 127.0.0.1：取链、防盗链头、边播边存都在服务端。
    final streamUrl = proxy == null
        ? source.url
        : proxy.streamUrl(_mediaKey(item), source.url, source.headers);
    final art = '${item['artwork'] ?? ''}';
    // 封面只接受 http(s)：data: 内联图与本地路径交给系统媒体控件会取不到。
    final coverUri = isRemoteHttpUrl(art)
        ? Uri.tryParse(cachedArtworkUrl(art))
        : null;
    await player.open(
      streamUrl,
      headers: proxy == null ? source.headers : null,
      meta: MediaMeta(
        id: '${item['id'] ?? source.url}',
        title: '${item['title'] ?? '未知歌曲'}',
        artist: '${item['artist'] ?? ''}',
        album: '${item['album'] ?? ''}',
        artUri: coverUri,
        duration: _durationOf(item),
      ),
    );
  }

  void _recordHistory(Map<String, dynamic> item) {
    try {
      // 延迟读取，避免引入硬循环依赖；失败静默。
      _ref.read(historyProvider.notifier).record(item);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '记录播放历史失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
    // 通知来源插件上报播放（可选能力，失败静默）。
    unawaited(_reportPlay(item));
  }

  /// 把「真正开始播放」通知给来源插件，用于平台侧的最近收听/播放历史。
  Future<void> _reportPlay(Map<String, dynamic> item) async {
    final pluginId = '${item['_pluginId'] ?? ''}';
    if (pluginId.isEmpty) return;
    try {
      final repo = await _ref.read(pluginRepositoryProvider.future);
      final plugin = repo.plugins.where((p) => p.id == pluginId).firstOrNull;
      if (plugin == null || !plugin.isPm) return;
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      await rt.reportPlay(item);
    } catch (_) {
      // 上报是尽力而为，不影响播放。
    }
  }

  Duration? _durationOf(Map<String, dynamic> item) {
    final raw = item['duration'];
    final secs = raw is int ? raw : int.tryParse('${raw ?? ''}');
    if (secs == null || secs <= 0) return null;
    return Duration(seconds: secs);
  }

  /// 歌词缓存（曲目 id → 歌词，null 表示「确认无歌词」避免重复拉取）。
  final Map<String, LyricResult?> _lyricCache = {};

  /// 获取歌词（原文 + 翻译）。
  ///
  /// 顺序与 MusicFree 官方一致：**条目自带歌词** → 来源插件的 `getLyric` →
  /// 按音源 key 找其它声明了 `getLyric` 的插件兜底。拿不到返回 null。
  ///
  /// 条目自带的 `rawLrc` / `lrc` 在官方是第一步就用的（`musicItem.rawLrc`），
  /// 因为 `lyric` 搜索类型的条目在搜索阶段就带回了歌词，再问一次插件纯属浪费。
  Future<LyricResult?> fetchLyric(Map<String, dynamic> item) async {
    final cacheKey =
        '${item['_pluginId'] ?? ''}:${item['id'] ?? item['title'] ?? ''}';
    if (_lyricCache.containsKey(cacheKey)) return _lyricCache[cacheKey];

    final embeddedLyricResult = await _embeddedLyric(item);
    if (embeddedLyricResult != null && embeddedLyricResult.raw.isNotEmpty) {
      _lyricCache[cacheKey] = embeddedLyricResult;
      return embeddedLyricResult;
    }

    final repo = await _ref.read(pluginRepositoryProvider.future);

    final ownerId = item['_pluginId'] as String?;
    final sourceKey = _sourceKeyOf(repo, item);
    final payload = stripTrackOrigin(item);

    final candidates = <PluginRecord>[];
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
    if (owner != null &&
        owner.enabled &&
        owner.supportedMethods.contains('getLyric')) {
      candidates.add(owner);
    }
    if (sourceKey != null) {
      for (final p in repo.plugins) {
        if (p.id == ownerId || !p.enabled) continue;
        if (!p.supportedMethods.contains('getLyric')) continue;
        if (!p.sourceKeys.contains(sourceKey)) continue;
        candidates.add(p);
      }
    }

    for (final plugin in candidates) {
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        final raw = await rt.getLyric(
          payload,
          sourceKey: sourceKey,
          timeout: const Duration(seconds: 30),
        );
        final lyric = await _extractLyric(raw);
        if (lyric != null && lyric.raw.isNotEmpty) {
          _lyricCache[cacheKey] = lyric;
          return lyric;
        }
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.lyric,
          '插件获取歌词失败',
          fields: {'plugin': plugin.platform, 'kind': describeError(e)},
          exception: e,
        );
      }
    }

    _lyricCache[cacheKey] = null; // 确认无歌词，避免重复拉取
    return null;
  }

  /// 单曲详情（来源插件实现了 getMusicInfo 才有值）。
  Future<Map<String, dynamic>?> fetchMusicInfo(
    Map<String, dynamic> item,
  ) async {
    final plugin = await _ownerPlugin(item);
    if (plugin == null || !plugin.supportedMethods.contains('getMusicInfo')) {
      return null;
    }
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      return await rt.getMusicInfo(stripTrackOrigin(item));
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取歌曲详情失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 评论列表（来源插件实现了 getMusicComments 才有值）。
  ///
  /// `isEnd` 透传插件的分页信号，避免用「这一页是空的」来猜结束
  /// （部分平台的空页也可能还有下一页）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> fetchMusicComments(
    Map<String, dynamic> item, {
    int page = 1,
    String sort = 'hot',
  }) async {
    const empty = (
      data: <Map<String, dynamic>>[],
      isEnd: true,
    );
    final plugin = await _ownerPlugin(item);
    if (plugin == null ||
        !plugin.supportedMethods.contains('getMusicComments')) {
      return empty;
    }
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      return await rt.getMusicComments(
        stripTrackOrigin(item),
        page: page,
        sort: sort,
      );
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取评论失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return empty;
    }
  }

  /// 导入分享链接（歌单/单曲），依次尝试支持导入的插件。
  ///
  /// 返回带来源标记的曲目列表；没有插件能处理时返回空列表。
  Future<List<Map<String, dynamic>>> importShared(String url) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    for (final plugin in repo.enabledPlugins) {
      final canSheet = plugin.supportedMethods.contains('importMusicSheet');
      final canItem = plugin.supportedMethods.contains('importMusicItem');
      if (!canSheet && !canItem) continue;
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        if (canSheet) {
          final tracks = await rt.importMusicSheet(url);
          if (tracks.isNotEmpty) {
            return tracks.map((t) => tagTrackOrigin(t, plugin)).toList();
          }
        }
        if (canItem) {
          final track = await rt.importMusicItem(url);
          if (track != null) {
            return [tagTrackOrigin(track, plugin)];
          }
        }
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.plugin,
          '导入分享链接失败',
          fields: {'plugin': plugin.platform, 'kind': describeError(e)},
          exception: e,
        );
      }
    }
    return const [];
  }

  /// 推荐歌单标签。返回的每个标签都带 `_pluginId`，便于后续按插件拉歌单；
  /// 同时带上 `platform`，与官方 `resetMediaItem` 一致（标签也算条目）。
  Future<List<Map<String, dynamic>>> fetchRecommendSheetTags(
    PluginRecord plugin,
  ) async {
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      final tags = await rt.getRecommendSheetTags();
      return [for (final t in tags) tagItemOrigin(t, plugin)];
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取推荐歌单标签失败',
        fields: {'plugin': plugin.platform, 'kind': describeError(e)},
        exception: e,
      );
      return const [];
    }
  }

  /// 按标签分页获取推荐歌单（[tag] 为标签对象）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> fetchRecommendSheets(
    PluginRecord plugin,
    Map<String, dynamic> tag, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    final res = await rt.getRecommendSheetsByTag(
      stripTrackOrigin(tag),
      page: page,
    );
    return (
      data: [for (final s in res.data) tagItemOrigin(s, plugin)],
      isEnd: res.isEnd,
    );
  }

  /// 歌单详情（歌曲列表）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> fetchSheetSongs(
    PluginRecord plugin,
    Map<String, dynamic> sheet, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    final res = await rt.getMusicSheetInfo(stripTrackOrigin(sheet), page: page);
    return (
      data: [for (final s in res.data) tagTrackOrigin(s, plugin)],
      isEnd: res.isEnd,
    );
  }

  /// 歌手作品（单曲 / 专辑）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> fetchArtistWorks(
    PluginRecord plugin,
    Map<String, dynamic> artist, {
    int page = 1,
    String type = 'music',
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    final res = await rt.getArtistWorks(
      stripTrackOrigin(artist),
      page: page,
      type: type,
    );
    return (
      data: [
        for (final s in res.data)
          type == 'music'
              ? tagTrackOrigin(s, plugin)
              : tagItemOrigin(s, plugin),
      ],
      isEnd: res.isEnd,
    );
  }

  /// 专辑详情（歌曲列表）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> fetchAlbumSongs(
    PluginRecord plugin,
    Map<String, dynamic> album, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    final res = await rt.getAlbumInfo(stripTrackOrigin(album), page: page);
    return (
      data: [for (final s in res.data) tagTrackOrigin(s, plugin)],
      isEnd: res.isEnd,
    );
  }

  Future<PluginRecord?> _ownerPlugin(Map<String, dynamic> item) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    final ownerId = item['_pluginId'] as String?;
    if (ownerId == null) return null;
    return repo.plugins.where((p) => p.id == ownerId).firstOrNull;
  }

  /// 条目自带的歌词（MusicFree 官方 `getLyric` 的第一步）。
  ///
  /// 候选字段的优先级集中在 [embeddedLyric] 里；这里只负责把可能是 URL 的值
  /// 真正下载下来。
  Future<LyricResult?> _embeddedLyric(Map<String, dynamic> item) async {
    final draft = embeddedLyric(item);
    return draft == null ? null : _materializeLyric(draft);
  }

  /// 从脚本返回值里提取歌词原文与翻译。
  ///
  /// 兼容字符串 / `{lyric|rawLrc|lrc}` / `{translation|trans}` 等形态，
  /// 以及 MusicFree 的 `{rawLrc, translation}`（两者都是带时间戳的 LRC）。
  ///
  /// `lrc` 在官方是**已废弃的歌词 URL**，部分插件（如咪咕）仍返回地址而非文本。
  /// 直接当文本显示会把 URL 渲染成歌词，这里识别出 http(s) 后先下载再解析。
  Future<LyricResult?> _extractLyric(dynamic raw) async {
    final draft = parseLyricPayload(raw);
    return draft == null ? null : _materializeLyric(draft);
  }

  /// 把歌词草稿里的 URL 下载成文本，再组装成 [LyricResult]。
  Future<LyricResult?> _materializeLyric(LyricDraft draft) async {
    final main = await _resolveLrcText(draft.main);
    if (main.isEmpty) return null;
    final trans = draft.translation;
    return LyricResult(
      main,
      translation: trans == null ? null : await _resolveLrcText(trans),
    );
  }

  /// 把「可能是歌词 URL」的值解析成歌词文本。
  ///
  /// 只有 http(s) 才下载；普通文本原样返回，因此对绝大多数插件零额外开销。
  Future<String> _resolveLrcText(String value) async {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      return value;
    }
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        final request = await client.getUrl(uri);
        final response = await request.close().timeout(
          const Duration(seconds: 15),
        );
        if (response.statusCode != 200) return '';
        final bytes = await consolidateHttpClientResponseBytes(
          response,
        ).timeout(const Duration(seconds: 15));
        return utf8.decode(bytes, allowMalformed: true).trim();
      } finally {
        client.close();
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.lyric,
        '下载歌词失败',
        fields: {'host': hostOf(value), 'kind': describeError(e)},
        exception: e,
      );
      return '';
    }
  }

  /// 只有 http(s) 源才走本地代理；其它协议（如本地文件）保持直连。
  bool _canProxy(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && (uri.isScheme('http') || uri.isScheme('https'));
  }

  /// 一首歌的稳定缓存键：来源插件 + 曲目 id + 音质。
  ///
  /// 播放地址会变（带签名），但同一首歌应复用同一份链接缓存与音频缓存。
  String _mediaKey(Map<String, dynamic> item, [AudioQuality? quality]) {
    final AudioQuality q = quality ?? _ref.read(audioQualityProvider);
    final owner = '${item['_pluginId'] ?? ''}';
    final id = '${item['id'] ?? item['title'] ?? ''}';
    final artist = '${item['artist'] ?? ''}';
    return '$owner:$id:$artist:${q.musicFreeValue}';
  }

  /// 预取队列里下一首的播放源（静默，不改队列、不发声）。
  Future<void> prefetchNext() async {
    final items = _ref.read(playQueueProvider);
    if (items.length < 2) return;
    final mode = _ref.read(playModeProvider);
    if (mode == PlayMode.singleLoop) return;
    var next = _ref.read(playQueueProvider.notifier).index + 1;
    if (next >= items.length) {
      if (mode == PlayMode.sequential) return;
      next = 0;
    }
    final item = items[next];
    final proxy = MediaProxyServer.instance;
    if (proxy == null) return;
    try {
      // 只需登记：切歌时播放器请求那条虚拟地址，代理自己决定用本地缓存、
      // 链接缓存还是现取链——预取与正式播放走同一条路径。
      if (_canProxyTrack(item)) {
        proxy.registerTrack(
          _mediaKey(item),
          item: item,
          quality: _ref.read(audioQualityProvider).musicFreeValue,
        );
      }
      final art = '${item['artwork'] ?? ''}';
      if (art.isNotEmpty) await proxy.prefetchCover(art);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '预取下一首失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 从列表的某一首开始播放：替换队列并定位。
  Future<void> playFromList(List<Map<String, dynamic>> items, int index) async {
    if (items.isEmpty) return;
    final queue = _ref.read(playQueueProvider.notifier);
    queue.setAll(items, index: index);
    try {
      await playItem(items[index.clamp(0, items.length - 1)]);
    } catch (_) {
      // 错误已在 playItem 内提示，这里吞掉避免 UI 抛未捕获异常。
    }
  }

  /// 播放全部：替换队列并从第一首开始。
  Future<void> playAll(List<Map<String, dynamic>> items) =>
      playFromList(items, 0);

  /// 随机播放：打乱后从第一首开始。
  Future<void> shufflePlay(List<Map<String, dynamic>> items) async {
    if (items.isEmpty) return;
    final queue = _ref.read(playQueueProvider.notifier);
    queue.setAll(items);
    queue.shuffle();
    final shuffled = _ref.read(playQueueProvider);
    if (shuffled.isEmpty) return;
    await safePlay(shuffled.first);
  }

  /// 加入队列末尾（不打断当前播放）。
  void enqueue(List<Map<String, dynamic>> items) {
    if (items.isEmpty) return;
    _ref.read(playQueueProvider.notifier).appendAll(items);
    _toast('已加入播放队列（${items.length} 首）');
  }

  /// 设为下一首播放。
  void playNext(List<Map<String, dynamic>> items) {
    if (items.isEmpty) return;
    _ref.read(playQueueProvider.notifier).insertNext(items);
    _toast(items.length > 1 ? '已将 ${items.length} 首设为下一首播放' : '已设为下一首播放');
  }

  /// 播放/暂停切换。
  ///
  /// 恢复的快照只有元信息、播放器里并没有真正加载过媒体；此时点「播放」需
  /// 重新解析并加载当前曲，而不是对空播放器调 play()。
  Future<void> togglePlay() async {
    final player = _ref.read(audioPlayerProvider);
    final current = _ref.read(playQueueProvider.notifier).current;
    final fallback = _ref.read(nowPlayingProvider);
    final target = current ?? fallback;
    if (target == null) return;
    final currentId = '${target['id'] ?? ''}';

    // 以「用户看到的状态」为准：点击后图标已乐观切换，不能被播放器尚未
    // 更新的真实状态误判成同向重复点击。
    final displayedPlaying =
        _ref.read(playbackIntentProvider) ?? player.playing;

    // 暂停：图标立即切回，真实暂停在后台完成。
    if (displayedPlaying) {
      _ref.read(playbackIntentProvider.notifier).setOptimistic(false);
      if (player.hasLoaded(currentId)) {
        await player.pause();
      } else {
        // 还在解析 / 未加载：取消这次播放请求即可。
        _playGeneration++;
        _ref.read(playbackStageProvider.notifier).reset();
      }
      return;
    }

    // 播放：图标立即切到暂停，取链在后台继续（失败会回滚并提示）。
    _ref.read(playbackIntentProvider.notifier).setOptimistic(true);
    // 「已加载」还要确认引擎里确有可播媒体：iOS 重启后首次 open 可能
    // 返回成功但没解析出时长（duration 恒为 0），此时直接 play() 会空转，
    // 表现为「没有时长且反复点也没用」。这种情况按未加载处理，重新解析。
    final engineReady =
        player.hasLoaded(currentId) &&
        (player.playing || player.duration > Duration.zero);
    if (engineReady) {
      await player.play();
      return;
    }
    // 尚未加载（如重启后恢复的快照、或点的是队列里另一首）：重新解析并播放。
    // 若是恢复的当前曲，从上次退出的位置继续，而不是从头开始。
    final resumeAt = player.resumePositionFor(currentId);
    await safePlay(target);
    if (resumeAt != null) {
      await player.seek(resumeAt);
      player.clearResumeState();
    }
  }

  /// 上一首 / 下一首。[auto] 表示由「播放完成」触发，需遵守播放模式。
  Future<void> skip({required bool next, bool auto = false}) async {
    final queue = _ref.read(playQueueProvider.notifier);
    final items = _ref.read(playQueueProvider);
    if (items.isEmpty) return;

    final mode = _ref.read(playModeProvider);
    if (auto && mode == PlayMode.singleLoop) {
      await safePlay(items[queue.index]);
      return;
    }

    var nextIndex = next ? queue.index + 1 : queue.index - 1;
    if (nextIndex >= items.length) {
      // 顺序播放到末尾停止；否则回到开头
      if (mode == PlayMode.sequential && auto) {
        await _ref.read(audioPlayerProvider).pause();
        return;
      }
      nextIndex = 0;
    }
    if (nextIndex < 0) nextIndex = items.length - 1;

    queue.jumpTo(nextIndex);
    await safePlay(items[nextIndex], auto: auto);
  }

  Future<void> _playNextOnComplete() => skip(next: true, auto: true);

  Timer? _errorProbeTimer;
  String? _errorProbeItemId;
  Duration _errorProbePosition = Duration.zero;

  /// 顺序播放中连续几首取链失败就停止（用户手动点播不计入）。
  int _consecutiveResolveFailures = 0;

  /// 自动连播时取链失败：累计计数，达到上限停止并暂停，不再往后跳。
  void _onAutoPlayResolveFailed() {
    final limit = _ref.read(consecutiveFailureLimitProvider).value;
    _consecutiveResolveFailures++;

    // 0 表示不自动跳下一首：停在这一首即可（playItem 已经报告失败）。
    if (limit == 0) {
      AppLogger.instance.info(
        LogModule.playback,
        '连续失败上限为 0，停止自动切歌',
        fields: {'limit': '0'},
      );
      return;
    }
    if (_consecutiveResolveFailures >= limit) {
      _consecutiveResolveFailures = 0;
      final player = _ref.read(audioPlayerProvider);
      player.pause();
      _toast('连续 $limit 首取链失败，已停止播放');
      AppLogger.instance.error(
        LogModule.playback,
        '连续取链失败达到上限，停止播放',
        fields: {'limit': '$limit'},
      );
      return;
    }
    // 还没到上限：顺延到下一首，避免队列卡死在放不了的歌上。
    unawaited(skip(next: true, auto: true));
  }

  /// 播放失败（解码/网络错误）处理。
  ///
  /// media_kit 的 error 流会把 mpv 日志里所有 error 行都发上来，其中大量是
  /// 可恢复的瞬时错误（如首次 open 的 "Failed to open"、分片重试），mpv 会
  /// 自行恢复。所以这里**不立即判死**：收到错误后延迟采样，若届时曲目已正常
  /// 推进/在播放，就忽略；只有确实卡住不动，才提示并自动跳下一首。
  void _handlePlayError(Map<String, dynamic>? item, String message) {
    // 去重：同一曲目只挂一个探测。
    final id = '${item?['id'] ?? ''}';
    if (_errorProbeTimer?.isActive == true && _errorProbeItemId == id) return;

    _errorProbeItemId = id;
    _errorProbeTimer?.cancel();
    final player = _ref.read(audioPlayerProvider);
    _errorProbePosition = player.position;

    _errorProbeTimer = Timer(const Duration(seconds: 3), () {
      final cur = _ref.read(nowPlayingProvider);
      if ('${cur?['id'] ?? ''}' != id) return; // 已经切走了
      final nowPos = player.position;
      final playing = player.playing;
      // 3 秒后仍在推进或处于播放态 → 说明 mpv 已自行恢复，忽略该错误。
      if (playing && nowPos > _errorProbePosition) return;
      if (nowPos > _errorProbePosition) return;
      // 用户主动暂停导致的「不推进」不是故障，不能据此跳歌。
      if (player.userPaused) return;
      // 确实卡住：先提示，再等一段时间才跳下一首。
      // 留出这段间隔，一是让用户看清失败原因，二是给仍在重试的链接一个机会
      // （iOS 上偶发 Too many open files 会在几秒后自愈）。
      //
      // 这里必须落日志：用户看到的是 toast，关掉就没了；日志是事后唯一线索。
      final nowPlaying = _ref.read(nowPlayingProvider);
      AppLogger.instance.error(
        LogModule.playback,
        '播放失败，稍后自动跳下一首',
        fields: {
          'track': _trackLabel(nowPlaying ?? const {}),
          'plugin': '${nowPlaying?['_pluginId'] ?? '未知'}',
          'kind': describeError(message),
          'reason': elide(message, max: 160),
          'position': '${nowPos.inSeconds}s',
          'retryAfter': '${_failSkipDelay.inSeconds}s',
        },
      );
      _toast('播放失败: $message，${_failSkipDelay.inSeconds} 秒后跳下一首');
      final items = _ref.read(playQueueProvider);
      if (items.length <= 1) return;
      _skipAfterFailureTimer?.cancel();
      _skipAfterFailureTimer = Timer(_failSkipDelay, () {
        // 期间用户可能已手动切歌或暂停，确认仍是同一首再跳。
        final current = _ref.read(nowPlayingProvider);
        if ('${current?['id'] ?? ''}' != id) return;
        if (_ref.read(audioPlayerProvider).userPaused) return;
        skip(next: true, auto: true);
      });
    });
  }

  /// 播放失败后延迟多久才自动跳下一首。
  static const Duration _failSkipDelay = Duration(seconds: 5);
  Timer? _skipAfterFailureTimer;

  void _reportPlayFailure(Map<String, dynamic> item, String message) {
    _markPlaybackFailed();
    _handlePlayError(item, message);
  }

  /// 本次播放确定失败：回滚乐观播放态，并在控件上展示失败文案。
  void _markPlaybackFailed() {
    _ref.read(playbackIntentProvider.notifier).clear();
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.failed);
  }

  Future<void> safePlay(Map<String, dynamic> item, {bool auto = false}) async {
    try {
      await playItem(item, auto: auto);
    } catch (_) {
      // 失败提示已在 playItem 内给出，这里只负责不让异常继续外抛。
    }
  }

  /// 手动刷新当前曲目的播放链接：丢弃缓存，强制重新向音源取链。
  ///
  /// 适用场景：链接过期 / 卡顿 / 换音源后想重新解析。会保留队列与当前曲目，
  /// 从当前进度继续（取链成功后 seek 回原位置；失败则回到开头）。
  /// 返回 true 表示刷新成功。
  Future<bool> refreshCurrent() async {
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return false;

    final player = _ref.read(audioPlayerProvider);
    final position = player.position;
    final cacheKey = _mediaKey(item);
    // 先淘汰可能已失效的缓存链接，确保真正重新请求音源。
    MediaLinkCache.instance?.remove(cacheKey);

    final generation = ++_playGeneration;
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.resolving);

    void reportStage(PlaybackStage stage) {
      if (generation != _playGeneration) return;
      _ref.read(playbackStageProvider.notifier).set(stage);
    }

    final proxy = MediaProxyServer.instance;
    final viaProxy = proxy != null && _canProxyTrack(item);

    ResolvedSource source;
    if (viaProxy) {
      // 与正常播放走同一条路径：刷新后依然边播边存、依然能在下次直接命中
      // 本地缓存，不会因为「刷新过一次」就退化成直连远端。
      try {
        final ready = await proxy.prepareStream(cacheKey).timeout(_prepareTimeout);
        if (!ready) {
          if (generation != _playGeneration) return false;
          _markPlaybackFailed();
          _toast('刷新播放链接失败: ${item['title'] ?? ''}');
          return false;
        }
      } on TimeoutException {
        AppLogger.instance.warn(
          LogModule.resolve,
          '刷新时预解析超时，仍尝试打开',
          fields: {'track': _trackLabel(item)},
        );
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.resolve,
          '刷新时预解析异常',
          fields: {'track': _trackLabel(item), 'kind': describeError(e)},
          exception: e,
        );
      }
      if (generation != _playGeneration) return false;
      source = ResolvedSource(
        proxy.registerTrack(
          cacheKey,
          item: item,
          quality: _ref.read(audioQualityProvider).musicFreeValue,
        ),
      );
    } else {
      final repo = await _ref.read(pluginRepositoryProvider.future);
      try {
        source = await _resolveUrl(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
      } catch (e) {
        if (generation != _playGeneration) return false;
        _markPlaybackFailed();
        _toast('刷新播放链接失败: ${item['title'] ?? ''}（$e）');
        return false;
      }
      if (generation != _playGeneration) return false;
    }

    try {
      await _openSource(item, source);
      if (generation != _playGeneration) return false;
      // 尽量回到刷新前的位置；接近结尾则从头开始。
      final total = _durationOf(item);
      if (position > Duration.zero &&
          total != null &&
          position < total - const Duration(seconds: 2)) {
        await player.seek(position);
      }
      _ref.read(playbackStageProvider.notifier).reset();
      _toast('已刷新播放链接');
      return true;
    } catch (e) {
      if (generation != _playGeneration) return false;
      _reportPlayFailure(item, '$e');
      return false;
    }
  }

  void _toast(String message) {
    // 底部有播放胶囊，提示统一走顶部浮层。
    TopToast.show(message);
  }

  // ---------------------------------------------------------------------------
  // 本地代理回调：取链与兜底下沉到代理层后，由这里提供实现
  // ---------------------------------------------------------------------------

  /// 代理需要取链时调用：复用 [_resolveUrl]，把阶段/插件名回报给代理。
  Future<ProxiedSource?> resolveForProxy(
    Map<String, dynamic> item,
    String quality, {
    required void Function(MediaResolveProgress progress) onProgress,
  }) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    try {
      final ownerId = item['_pluginId'] as String?;
      final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
      final source = await _resolveUrl(
        repo,
        item,
        onPlugin: (name, index, total) => onProgress(
          ResolvingProgress(pluginName: name, index: index, total: total),
        ),
      );
      return ProxiedSource(
        source.url,
        source.headers,
        owner?.disableLinkCache != true,
      );
    } catch (e) {
      AppLogger.instance.error(
        LogModule.resolve,
        '代理取链最终失败',
        fields: {'track': _trackLabel(item), 'kind': describeError(e)},
        exception: e,
      );
      onProgress(const ResolvingProgress());
      return null;
    }
  }

  /// 代理上报取链进度 → 转成播放阶段文案。
  ///
  /// 只采纳「当前曲目、且本次取链尚未结束」的进度：切歌后上一首的代理请求
  /// 仍可能继续跑，播放成功后代理也可能因并发的 Range 请求迟到上报。若照单
  /// 全收，已经出声的歌会再弹一遍换源文案，刷新按钮也会一直转圈。
  void _reportResolveProgress(String cacheKey, MediaResolveProgress progress) {
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return;
    if (_mediaKey(item) != cacheKey) return;
    final stages = _ref.read(playbackStageProvider.notifier);
    if (!stages.acceptProgress()) return;
    switch (progress) {
      case LinkExpiredProgress():
        _ref
            .read(playbackStageProvider.notifier)
            .set(PlaybackStage.linkExpired);
      case ResolvingProgress(:final pluginName, :final index, :final total):
        if (pluginName == null) {
          _ref.read(playbackStageProvider.notifier).set(PlaybackStage.resolving);
        } else {
          _ref
              .read(playbackStageProvider.notifier)
              .set(
                FallbackStage(
                  pluginName: pluginName,
                  index: index ?? 1,
                  total: total ?? 1,
                ),
              );
        }
    }
  }

  /// 代理发现播放链接已过期：淘汰缓存，让播放器重新请求（代理会重新取链）。
  void _handleLinkExpired(String cacheId) {
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return;
    final key = _mediaKey(item);
    MediaLinkCache.instance?.remove(key);
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.linkExpired);
    AppLogger.instance.warn(
      LogModule.proxy,
      '播放链接已过期，淘汰缓存后重新取链',
      fields: {'cacheId': cacheId, 'track': _trackLabel(item)},
    );
  }

  /// 解析播放地址：**先来源插件自带取链 → 失败再按音源 key 找其它插件兜底**。
  ///
  /// 兜底只在目标插件开启了「允许被兜底调用」时参与；全部失败统一报
  /// 「无法获取有效的播放链接」。
  Future<ResolvedSource> _resolveUrl(
    PluginRepository repo,
    Map<String, dynamic> item, {
    bool forceRefresh = false,
    void Function(PlaybackStage stage)? onStage,
    void Function(String pluginName, int index, int total)? onPlugin,
  }) async {
    final ownerId = item['_pluginId'] as String?;
    final quality = _ref.read(audioQualityProvider);
    final payload = stripTrackOrigin(item);
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;

    // 命中链接缓存（10 分钟内）直接复用，避免每次切歌都请求音源。
    // 播放失败后的重试传 forceRefresh，跳过缓存重新向音源要地址。
    // 插件声明 cacheControl: "no-store" 时链接可复用性差，整条缓存链路都跳过。
    final cacheKey = _mediaKey(item, quality);
    final cacheable = owner?.disableLinkCache != true;
    final cached = (forceRefresh || !cacheable)
        ? null
        : MediaLinkCache.instance?.get(cacheKey);
    if (cached != null) {
      AppLogger.instance.info(
        LogModule.resolve,
        '命中播放链接缓存',
        fields: {
          'track': _trackLabel(item),
          'plugin': owner?.platform ?? '未知',
          'quality': quality.musicFreeValue,
        },
      );
      return ResolvedSource(cached.url, cached.headers);
    }

    onStage?.call(PlaybackStage.resolving);
    Object? primaryError;
    // 认证/设置类错误不参与跨插件兜底：换插件也不会替用户填 Token。
    var allowFallback = true;
    // 音源 key 提前算好：主插件失败时也要按 (插件, key) 记熔断。
    final sourceKeyForBreaker = _sourceKeyOf(repo, item);

    // 1) 来源插件自带取链（用户可对该插件勾选「禁用取链」直接走兜底）。
    if (owner != null && owner.enabled && owner.canProvideMediaSource) {
      if (owner.disableResolve) {
        AppLogger.instance.info(
          LogModule.resolve,
          '来源插件已禁用取链，直接走兜底',
          fields: {'track': _trackLabel(item), 'plugin': owner.platform},
        );
      } else {
        onStage?.call(PlaybackStage.resolving);
        try {
          final source = await _resolveWith(owner, payload, quality);
          if (sourceKeyForBreaker != null) {
            _ref
                .read(circuitBreakerProvider)
                .recordSuccess(BreakerKey(owner.id, sourceKeyForBreaker));
          }
          AppLogger.instance.info(
            LogModule.resolve,
            '来源插件取链成功',
            fields: {
              'track': _trackLabel(item),
              'plugin': owner.platform,
              'quality': quality.musicFreeValue,
              'host': hostOf(source.url),
            },
          );
          _remember(cacheKey, source, cacheable: cacheable);
          return source;
        } catch (e) {
          primaryError = e;
          if (_skipFallback(e)) allowFallback = false;
          if (sourceKeyForBreaker != null) {
            _ref
                .read(circuitBreakerProvider)
                .recordFailure(BreakerKey(owner.id, sourceKeyForBreaker));
          }
          AppLogger.instance.warn(
            LogModule.resolve,
            '来源插件取链失败，转入兜底',
            fields: {
              'track': _trackLabel(item),
              'plugin': owner.platform,
              'kind': describeError(e),
            },
            exception: e,
          );
          // 与 MusicFree 一致：插件取链失败时，条目自带的直链仍然可用。
          final direct = _directSource(item, quality);
          if (direct != null) {
            AppLogger.instance.info(
              LogModule.resolve,
              '插件取链失败，回退条目自带直链',
              fields: {'track': _trackLabel(item), 'plugin': owner.platform},
            );
            _remember(cacheKey, direct, cacheable: cacheable);
            return direct;
          }
        }
      }
    } else {
      // 插件没有实现 getMediaSource（如纯榜单/直链型插件）：与 MusicFree 一致，
      // 直接使用曲目自带的 url / qualities[quality].url。
      final direct = _directSource(item, quality);
      if (direct != null) {
        AppLogger.instance.info(
          LogModule.resolve,
          '使用条目自带直链',
          fields: {'track': _trackLabel(item)},
        );
        _remember(cacheKey, direct, cacheable: cacheable);
        return direct;
      }
      if (owner != null && !owner.canProvideMediaSource) {
        primaryError = StateError('该插件不提供播放链接');
      }
    }

    // 2) 跨插件兜底：同音源 key 的其它插件，按用户配置的兜底链排序。
    final key = sourceKeyForBreaker;
    if (key != null && allowFallback) {
      final breaker = _ref.read(circuitBreakerProvider);
      final chains = _ref.read(fallbackChainsProvider);
      final candidates = repo
          .fallbackCandidates(
            key,
            excludeId: ownerId,
            orderedIds: chains.chainFor(key),
          )
          // 熔断中的插件直接跳过，不浪费一次网络请求。
          .where((p) => !breaker.shouldSkip(BreakerKey(p.id, key)))
          .toList(growable: false);
      if (candidates.isNotEmpty) {
        // 主插件已失败（或被禁用），接下来换插件兜底：同步进度文案。
        onStage?.call(const FallbackStage(pluginName: ''));
        for (final (i, candidate) in candidates.indexed) {
          onPlugin?.call(candidate.platform, i + 1, candidates.length);
          try {
            final source = await _resolveWith(
              candidate,
              payload,
              quality,
              sourceKey: key,
            );
            breaker.recordSuccess(BreakerKey(candidate.id, key));
            AppLogger.instance.info(
              LogModule.resolve,
              '兜底取链成功',
              fields: {
                'track': _trackLabel(item),
                'plugin': candidate.platform,
                'sourceKey': key,
                'host': hostOf(source.url),
              },
            );
            _remember(cacheKey, source, cacheable: cacheable);
            return source;
          } catch (e) {
            breaker.recordFailure(BreakerKey(candidate.id, key));
            primaryError ??= e;
            AppLogger.instance.warn(
              LogModule.resolve,
              '兜底插件取链失败',
              fields: {
                'track': _trackLabel(item),
                'plugin': candidate.platform,
                'try': '${i + 1}/${candidates.length}',
                'kind': describeError(e),
              },
              exception: e,
            );
          }
        }
      }
    }

    AppLogger.instance.error(
      LogModule.resolve,
      '全部取链方式失败',
      fields: {
        'track': _trackLabel(item),
        'plugin': owner?.platform ?? '未知',
        'sourceKey': sourceKeyForBreaker ?? '无',
        'kind': describeError(primaryError),
      },
      exception: primaryError,
    );
    final ownerDisabled = owner != null && owner.disableResolve;
    throw StateError(ownerDisabled ? '来源插件已禁用取链，且没有可用的兜底插件' : '无法获取有效的播放链接');
  }

  /// 把解析结果写入链接缓存（失败静默）。
  ///
  /// [cacheable] 为 false（插件声明 `no-store`）时不写，避免复用很快就会失效的地址。
  void _remember(
    String cacheKey,
    ResolvedSource source, {
    bool cacheable = true,
  }) {
    if (!cacheable) return;
    MediaLinkCache.instance?.put(cacheKey, source.url, source.headers);
  }

  /// 从条目自带的直链取播放地址（MusicFree 的兜底顺序）。
  ///
  /// 取值规则见 [directTrackUrl]；直链通常没有防盗链头，取不到就是真的播不了，
  /// 交给上层继续兜底。
  ResolvedSource? _directSource(
    Map<String, dynamic> item,
    AudioQuality quality,
  ) {
    final url = directTrackUrl(item, quality);
    return url == null ? null : ResolvedSource(url);
  }

  /// 条目所属的音源标识：自身标记 → 旧数据的 lxSource → 插件声明的唯一 key。
  String? _sourceKeyOf(PluginRepository repo, Map<String, dynamic> item) {
    final tagged = item['_sourceKey'];
    if (tagged is String && tagged.isNotEmpty) return tagged;

    final legacy = item['lxSource'];
    if (legacy is String && legacy.isNotEmpty) return legacy;

    // 条目自带 source（聚合插件）时直接采用，不做任何平台名翻译。
    final rawSource = item['source'];
    if (rawSource is String && rawSource.isNotEmpty) return rawSource;

    final ownerId = item['_pluginId'] as String?;
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
    return owner == null ? null : primarySourceKey(owner);
  }

  /// 这些错误码换插件也无解，跳过跨插件兜底。
  static bool _skipFallback(Object error) {
    if (error is! PluginCallException) return false;
    return error.code == 'AUTH_REQUIRED' ||
        error.code == 'INVALID_SETTINGS' ||
        error.code == 'UNSUPPORTED';
  }

  Future<ResolvedSource> _resolveWith(
    PluginRecord plugin,
    Map<String, dynamic> payload,
    AudioQuality quality, {
    String? sourceKey,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    // 与官方一致：失败后隔 150ms 再试一次。不少平台的取链接口有瞬时抖动，
    // 单次失败就切兜底会白白换掉一个本来可用的插件。
    final source = await _getMediaSourceWithRetry(
      () => rt.getMediaSource(
        payload,
        quality.musicFreeValue,
        sourceKey: sourceKey,
      ),
    );
    if (source == null || source['url'] is! String) {
      throw StateError('插件未返回可播放地址');
    }
    final url = (source['url'] as String).trim();
    // 插件可能"成功"返回空串（上游临时无链），同样视为失败。
    if (url.isEmpty) {
      throw StateError('插件返回空播放地址');
    }
    final headers = (source['headers'] as Map?)
        ?.map((k, v) => MapEntry('$k', '$v'))
        .cast<String, String>();
    // UA 优先级：插件返回的 userAgent → headers 里的 user-agent（大小写不敏感）。
    final rawUa = source['userAgent'];
    final ua = (rawUa is String && rawUa.trim().isNotEmpty)
        ? rawUa.trim()
        : _headerValue(headers, 'user-agent');
    // 把最终 UA 规范化写回 headers，代理与缓存链路无需再分支处理。
    if (ua != null && ua.isNotEmpty) {
      headers?['User-Agent'] = ua;
    }
    final rawQuality = source['quality'];
    final qualityName = rawQuality is String && rawQuality.trim().isNotEmpty
        ? rawQuality.trim()
        : null;
    return ResolvedSource(
      url,
      headers,
      ua?.isNotEmpty == true ? ua : null,
      qualityName,
    );
  }

  /// 取链失败后重试一次（官方 `getMediaSource` 的 `retryCount = 1`）。
  ///
  /// 只重试"插件返回空/抛错"的情况；宿主调用超时会终止整个运行时，
  /// 那种情况下 [retry] 会直接抛出，不会重复等待一个已死掉的引擎。
  Future<Map<String, dynamic>?> _getMediaSourceWithRetry(
    Future<Map<String, dynamic>?> Function() retry,
  ) async {
    try {
      return await retry();
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.resolve,
        '取链失败，150ms 后重试一次',
        fields: {'kind': describeError(e)},
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    return retry();
  }

  /// 大小写不敏感地取请求头值。
  String? _headerValue(Map<String, String>? headers, String name) {
    if (headers == null) return null;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) {
        return entry.value.trim().isEmpty ? null : entry.value.trim();
      }
    }
    return null;
  }
}

final playerActionsProvider = Provider<PlayerActions>((ref) {
  final actions = PlayerActions(ref);
  final player = ref.read(audioPlayerProvider);
  // 播放完成后按播放模式自动切歌
  player.onCompleted(() {
    actions._playNextOnComplete();
  });
  // 解码/网络错误：提示 + 自动跳下一首，避免卡死在无声的当前曲。
  player.onError((message) {
    actions._handlePlayError(ref.read(nowPlayingProvider), message);
  });
  // 系统通知栏 / 锁屏 / 蓝牙耳机 的上一首、下一首。
  player.skipCallback = (next) {
    actions.skip(next: next);
  };

  // 把「取链 + 兜底」注入本地代理：播放器只拿虚拟路径，代理自己决定
  // 用本地缓存、链接缓存还是现取链。
  final proxy = MediaProxyServer.instance;
  if (proxy != null) {
    proxy.trackResolver = actions.resolveForProxy;
    proxy.onResolveProgress = actions._reportResolveProgress;
    proxy.onLinkExpired = actions._handleLinkExpired;
  }
  ref.onDispose(() => actions._skipAfterFailureTimer?.cancel());
  return actions;
});
