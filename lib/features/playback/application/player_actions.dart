import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/comment.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/media/media_contract.dart';
import '../../../shared/network/network_status.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/application/plugin_content_service.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../search/presentation/search_providers.dart';
import '../data/audio_player_service.dart';
import '../data/media_proxy_server.dart';
import '../domain/play_mode.dart';
import '../domain/playback_recovery.dart';
import 'queue_library_linker.dart';
import 'playback_generation.dart';
import 'source_resolver.dart';
import '../presentation/playback_providers.dart';
import '../../../shared/widgets/top_toast.dart';

/// 一次「解析结果」：可播放地址 + 底层需要的请求头（防盗链 Referer/UA 等）。
class ResolvedSource {
  const ResolvedSource(
    this.url, [
    this.headers,
    this.userAgent,
    this.quality,
    this.sourceIdentity,
    this.expiresAt,
    this.fileSourceId,
    this.filePath,
    this.startMs = 0,
    this.endMs,
  ]);

  final String url;
  final Map<String, String>? headers;

  /// 插件显式指定的 UA（已同时写进 headers，这里保留便于日志）。
  final String? userAgent;

  /// 插件回填的实际音质；未声明时为 null。
  final String? quality;

  /// 实际取到链接的来源 identity（跨来源/兜底时与曲目首选来源不同）。
  final String? sourceIdentity;

  /// 链接过期时间（Unix 毫秒）；未声明时为 null。
  final int? expiresAt;

  /// 文件源来源：文件源 id 与相对路径（`url` 此时可为空串）。
  final int? fileSourceId;
  final String? filePath;

  /// CUE 分轨区间（毫秒）。
  final int startMs;
  final int? endMs;

  /// 是否来自文件源（走 `FileSource.openRead`，不经过插件运行时）。
  bool get isFileSource => fileSourceId != null && (filePath ?? '').isNotEmpty;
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
      final mapped = _dedupeItems(result.data);
      // 记录是否还有下一页，供「加载更多」判断。
      _searchHasMore = !result.isEnd && mapped.isNotEmpty;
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
        _toast('加载更多失败: $e', isError: true);
      }
    }
  }

  /// 上一次搜索是否还有更多结果（控制「加载更多」按钮显隐）。
  bool _searchHasMore = false;
  bool get searchHasMore => _searchHasMore;

  /// 同一次返回内去重：曲目按宿主 identity，集合条目按「插件 + id」。
  static List<Object> _dedupeItems(List<Object> items) {
    final seen = <String>{};
    final out = <Object>[];
    for (final item in items) {
      final String key;
      if (item is Track) {
        key = item.identity.isNotEmpty
            ? item.identity
            : '${item.pluginId ?? ''}:${item.id ?? item.title}';
      } else if (item is MediaItem) {
        key = '${item.pluginId ?? ''}:${item.id}';
      } else {
        key = '';
      }
      if (key.isNotEmpty && key != ':' && !seen.add(key)) continue;
      out.add(item);
    }
    return out;
  }

  /// 播放代次：每次发起播放 +1。
  ///
  /// 取链、打开都是异步的；快速连点/自动切歌时，旧请求晚到会覆盖新曲目。
  /// 每次 await 之后比对代次，过期请求直接丢弃。
  final _gen = PlaybackGeneration();

  /// 取链与兜底（链接缓存、来源插件、条目直链、跨插件熔断）。
  late final SourceResolver _resolver = SourceResolver(_ref);

  /// 解析并播放一首歌（不改变队列）。
  ///
  /// [auto] 为 true 表示这是「顺序播放自动切下一首」触发的：只有这种场景
  /// 才会累计连续失败数并在达到上限时停止，用户手动点播不受影响。
  Future<void> playItem(Track item, {bool auto = false}) async {
    // 同步自增，保证「后点的歌」代次更高（不能放在 await 之后）。
    final generation = _gen.start();
    // 开启一条播放链路：从点歌到出声的所有日志都带同一个 trace。用
    // runWithTrace 走 zone-local，避免并发链路（快速连点/自动切歌）互相覆盖。
    await AppLogger.instance.runWithTrace(auto ? 'auto' : 'play', (
      trace,
    ) async {
      AppLogger.instance.info(
        LogModule.playback,
        auto ? '自动切歌' : '开始播放',
        fields: {
          ..._resolver.trackFields(item),
          'plugin': item.pluginId ?? '未知',
          'quality': _ref.read(audioQualityProvider).musicFreeValue,
        },
        trace: trace,
      );
      await _playItemBody(item, auto: auto, generation: generation);
    });
  }

  /// [playItem] 的实际流程（已进入 trace zone）。
  ///
  /// **流程形态是固定的，改动前先读 ARCHITECTURE.md §6.5。**
  ///
  /// ```
  /// 构造本地代理地址 → 交给 mpv → 结束
  /// ```
  ///
  /// 取链、兜底、边播边存全在代理的 HTTP 请求里完成，这里**不等待、不确认**：
  ///
  /// - 不许 `await` 取链（`prefetchAudio` 只能 `unawaited`）；
  /// - 不许在 open 之后加「确认加载」的等待或重开；
  /// - 判断「真的放出来了」只认位置推进，不认 `open()` 返回或 `playing`。
  ///
  /// 这几条都被打破过，后果分别是「界面已切歌、播放还在等取链」和
  /// 「失败被伪装成成功、永远转圈」（docs/pitfalls.md §16）。
  Future<void> _playItemBody(
    Track item, {
    required bool auto,
    required int generation,
  }) async {
    // 当前链路 trace（已由 runWithTrace 置于 zone-local）。
    final trace = AppLogger.instance.currentTrace;
    // 点击即切换图标：取链还没开始就把 UI 先置为「播放中」，避免不跟手。
    _ref.read(playbackIntentProvider.notifier).setOptimistic(true);
    // 打开进度通道：代理第一条进度（命中缓存 / 开始取链）要能进来，
    // 而 [_reportResolveProgress] 只在忙碌态才采纳。preparing 不显示文案，
    // 真正的文案由代理回报——这里只是「本轮已开始」的占位，不是编状态。
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.preparing);
    // 仓库初始化失败（目录不可写等）时不能把 UI 留在「加载中 + 乐观播放态」：
    // 那会一直等到兜底超时才恢复，用户看到的是「点了没反应」。
    final PluginRepository repo;
    try {
      repo = await _ref.read(pluginRepositoryProvider.future);
    } catch (e) {
      if (_gen.isStale(generation)) return;
      _markPlaybackFailed();
      _toast('播放失败: ${item.title}（插件仓库不可用）', isError: true);
      AppLogger.instance.error(
        LogModule.playback,
        '插件仓库初始化失败，放弃本次播放',
        fields: {..._resolver.trackFields(item), 'kind': describeError(e)},
        exception: e,
      );
      return;
    }
    if (_gen.isStale(generation)) return;
    final player = _ref.read(audioPlayerProvider);

    // 换到新曲：先把当前曲目推给 UI（封面/歌词/歌名立即跟着切换），
    // 紧接着下面的 open() 会用新虚拟路径替换引擎里的旧曲。
    // open 内部自带 stop，因此这里不必额外停一次。
    _ref.read(nowPlayingProvider.notifier).set(item);
    // 播放入库：未关联媒体库的曲目异步入库并回写队列/当前曲目。
    // 不阻塞播放流程（ARCHITECTURE §6.5），失败只记日志。
    if (item.id == null) {
      unawaited(_linkCurrentToLibrary(item, generation));
    }
    // 同步通知栏的队列位置（高亮当前曲）。
    player.updateQueueIndex(_ref.read(playQueueProvider.notifier).index);

    final cacheKey = _resolver.mediaKey(item);
    final proxy = MediaProxyServer.instance;

    // 本地音乐库来源优先：曲目已归档过，直接让代理提供本地文件的 HTTP 地址
    // （播放器与未来的 DLNA 都只认 HTTP）。本地文件缺失（被用户删了/移动了）
    // 时退回常规流程，按其它来源重新取链。
    final localUrl = _localSourceUrl(item, proxy);
    if (localUrl != null) {
      if (_gen.isStale(generation)) return;
      try {
        await _openSource(item, ResolvedSource(localUrl));
        if (_gen.isStale(generation)) return;
        _ref.read(playbackStageProvider.notifier).reset();
        _onPlaybackSucceeded(item);
        AppLogger.instance.info(
          LogModule.playback,
          '已发起播放（本地音乐库）',
          fields: {..._resolver.trackFields(item)},
          trace: trace,
        );
        unawaited(prefetchNext());
        return;
      } catch (e) {
        if (_gen.isStale(generation)) return;
        _reportPlayFailure(item, '$e', auto: auto);
        return;
      }
    }

    // 文件源来源（本地目录 / SMB / WebDAV / NFS / SFTP）：和本地归档一样，
    // 不需要向插件取链，直接由代理按 `FileSource.openRead` 转发 Range 流。
    // 文件源不可达时（文件被删、远端离线）不在这里报错，而是继续走下面的
    // 插件来源兜底——一首歌可能有多个来源，文件源只是其中之一。
    final fileSource = _fileSourceResolved(item, proxy);
    if (fileSource != null) {
      if (_gen.isStale(generation)) return;
      try {
        await _openSource(item, fileSource);
        if (_gen.isStale(generation)) return;
        _ref.read(playbackStageProvider.notifier).reset();
        _onPlaybackSucceeded(item);
        AppLogger.instance.info(
          LogModule.playback,
          '已发起播放（文件源）',
          fields: {..._resolver.trackFields(item)},
          trace: trace,
        );
        unawaited(prefetchNext());
        return;
      } catch (e) {
        if (_gen.isStale(generation)) return;
        _reportPlayFailure(item, '$e', auto: auto);
        return;
      }
    }

    // 代理可用时：只登记曲目、把虚拟地址交给播放器。
    // 「本地文件 → 链接缓存 → 取链 → 兜底」全部由代理在该请求内完成，
    // 播放器拿到的永远是一条本地地址，因此重播、预取都只需这一条路径。
    if (proxy != null && _canProxyTrack(item)) {
      // 一步到位：登记曲目拿到虚拟路径，立刻交给播放器打开。
      //
      // 「查本地文件 → 查链接缓存 → 取链 → 兜底」全部由代理在那次请求内部
      // 完成，播放器只管打开一条 127.0.0.1 的地址。切歌因此是**一次 open**，
      // 不存在「先等取链再 open」的空窗——那个空窗正是「界面已切到新歌、
      // 耳朵里还在放上一首」的根源。
      final url = proxy.registerTrack(
        cacheKey,
        item: item,
        quality: _ref.read(audioQualityProvider).musicFreeValue,
        // 连续失败计数在代理里做，它得知道这次是不是自动连播。
        auto: auto,
      );
      // 预热取链：**不 await**。它只是提前告诉代理「这首可能要播，先准备
      // 链接」，让链接命中的概率更高；mpv 该什么时候打开就什么时候打开。
      //
      // 以前这里是 `await prefetchAudio()`，等于让播放流程去等取链——取链
      // 是代理那一层的事，慢音源会把它拖到几十秒，而界面上已经切成新歌了。
      unawaited(proxy.prefetchAudio(cacheKey));
      if (_gen.isStale(generation)) return;
      try {
        // 只负责把虚拟地址交给引擎。取链、兜底、边播边存全在代理里发生，
        // 播放层不停下来确认「引擎有没有读到」——那属于引擎自己的事。
        await _openSource(item, ResolvedSource(url));
        if (_gen.isStale(generation)) return;
        _ref.read(playbackStageProvider.notifier).reset();
        _onPlaybackSucceeded(item);
        AppLogger.instance.info(
          LogModule.playback,
          '已发起播放',
          fields: {..._resolver.trackFields(item)},
          trace: trace,
        );
        unawaited(prefetchNext());
        if (item.artwork.isNotEmpty) {
          unawaited(proxy.prefetchCover(item.artwork));
        }
        return;
      } catch (e) {
        if (_gen.isStale(generation)) return;
        _reportPlayFailure(item, '$e', auto: auto);
        return;
      }
    }

    // 代理未启动（启动失败）：回退到「先取链再直连」的老路径。
    void reportStage(PlaybackStage stage) {
      if (_gen.isStale(generation)) return;
      _ref.read(playbackStageProvider.notifier).set(stage);
    }

    ResolvedSource source;
    try {
      source = await _resolver.resolve(repo, item, onStage: reportStage);
    } catch (e) {
      if (_gen.isStale(generation)) return;
      MediaLinkCache.instance?.remove(cacheKey);
      try {
        source = await _resolver.resolve(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
      } catch (e2) {
        if (_gen.isStale(generation)) return;
        _markPlaybackFailed();
        AppLogger.instance.error(
          LogModule.resolve,
          '强制刷新后仍取链失败，放弃本次播放',
          fields: {
            ..._resolver.trackFields(item),
            'plugin': item.pluginId ?? '未知',
            'kind': describeError(e2),
          },
          exception: e2,
          trace: trace,
        );
        _toast('播放失败: ${item.title}（$e2）', isError: true);
        if (auto) {
          MediaProxyServer.instance?.notePlaybackFailed(cacheKey, auto: auto);
        }
        return;
      }
    }
    if (_gen.isStale(generation)) return;

    // 直连路径：取链（代理不可用时只能自己来）→ 把地址交给引擎。
    // 取链是这条回退路径没法回避的，它本来就没有代理那一层。
    try {
      await _openSource(item, source);
      if (_gen.isStale(generation)) return;
      _ref.read(playbackStageProvider.notifier).reset();
      _onPlaybackSucceeded(item);
      AppLogger.instance.info(
        LogModule.playback,
        '已发起播放',
        fields: {..._resolver.trackFields(item)},
        trace: trace,
      );
      unawaited(prefetchNext());
    } catch (e) {
      if (_gen.isStale(generation)) return;
      _reportPlayFailure(item, '$e', auto: auto);
    }
  }

  /// 真的出声了：清掉自愈状态与失败跳歌定时器。
  ///
  /// 放在所有「播放成功」的出口，而不只是其中一个分支：代理路径、直连路径、
  /// 失败重试路径都可能成功，漏掉任何一条都会让上一首的退避定时器继续跑，
  /// 把已经开始的新播放又跳走。
  void _onPlaybackSucceeded(Track item) {
    _skipAfterFailureTimer?.cancel();
    _skipAfterFailureTimer = null;
    _cancelRecovery();
    _networkWaitTrackId = null;
  }

  /// 日志用的曲目字段：音源、歌名、歌手、曲目 id。
  ///
  /// 字段顺序固定为 source → track → artist → id，便于扫读和检索。
  /// 该曲目是否走本地代理（有来源插件 id 才能兜底解析；文件源来源也走代理）。
  bool _canProxyTrack(Track item) {
    final owner = item.pluginId ?? '';
    if (owner.isNotEmpty) return true;
    return item.trackSources.any((s) => s.isFileSource);
  }

  /// 曲目在本地音乐库里已有归档文件时，返回代理提供的本地 HTTP 地址。
  ///
  /// 文件不存在（被用户删除/移动）时返回 null，调用方退回常规取链。
  /// 本地来源挂在来源列表末尾、不改变首选来源 identity，所以这里按
  /// [Track.sourceOfPlugin] 查找，而不是只看 [Track.primarySource]。
  ///
  /// [proxy.localFileUrl] 会同步 stat 文件并返回 null，所以文件缺失时
  /// 这里自然得到 null，不会把不存在的路径交给播放器。
  String? _localSourceUrl(Track item, MediaProxyServer? proxy) {
    if (proxy == null) return null;
    final local = item.sourceOfPlugin(kLocalPluginId);
    if (local == null || local.id.isEmpty) return null;
    return proxy.localFileUrl(local.id);
  }

  /// 曲目有文件源来源时，返回代理提供的 `/filesrc` 地址对应的解析结果。
  ///
  /// 只做登记与地址构造，不在这里 stat 远端文件：文件是否存在、是否可达
  /// 由代理在真正收到 HTTP 请求时判断（文件源可能离线，stat 会卡住播放
  /// 流程，违反 §6.5「点播放只构造地址」）。有多个文件源来源时取第一个
  /// 可用（按 `priority` 升序）。CUE 分轨区间随结果带出，交给播放器裁剪。
  ResolvedSource? _fileSourceResolved(Track item, MediaProxyServer? proxy) {
    if (proxy == null) return null;
    final fileSources =
        item.trackSources
            .where((s) => s.isFileSource && s.pluginId != kLocalPluginId)
            .toList()
          ..sort((a, b) => a.priority.compareTo(b.priority));
    if (fileSources.isEmpty) return null;
    final source = fileSources.first;
    final fileSourceId = source.fileSourceId;
    final path = source.filePath ?? '';
    if (fileSourceId == null || path.isEmpty) return null;
    final url = proxy.fileSourceUrl(
      _resolver.mediaKey(item),
      fileSourceId: fileSourceId,
      path: path,
      startMs: source.startMs,
      endMs: source.endMs,
    );
    if (url == null) return null;
    return ResolvedSource(
      url,
      null,
      null,
      null,
      source.identity,
      null,
      fileSourceId,
      path,
      source.startMs,
      source.endMs,
    );
  }

  /// 用已解析出的地址打开播放器（含本地代理登记与封面地址改写）。
  Future<void> _openSource(Track item, ResolvedSource source) async {
    final player = _ref.read(audioPlayerProvider);
    final proxyServer = MediaProxyServer.instance;
    // 本地音乐库来源：resolver 返回的是文件系统路径（非 http），同样交给
    // 代理转成 HTTP 地址再给播放器，播放器永远只连 127.0.0.1。
    final isLocalFile =
        source.sourceIdentity?.startsWith(kLocalIdentityPrefix) == true;
    // 虚拟路径（127.0.0.1 的 /stream/ 地址）已经由代理托管，不能再套一层。
    final alreadyProxied =
        proxyServer != null && source.url.startsWith(proxyServer.baseUrl);
    final proxy = (!alreadyProxied && _canProxy(source.url))
        ? proxyServer
        : null;
    String streamUrl;
    if (source.isFileSource && proxyServer != null) {
      // 文件源来源：由代理按 `FileSource.openRead` 转发 Range 流。
      streamUrl =
          proxyServer.fileSourceUrl(
            _resolver.mediaKey(item),
            fileSourceId: source.fileSourceId!,
            path: source.filePath!,
            startMs: source.startMs,
            endMs: source.endMs,
          ) ??
          source.url;
    } else if (isLocalFile && proxyServer != null) {
      streamUrl =
          proxyServer.localFileUrl(source.url) ??
          (_canProxy(source.url)
              ? proxyServer.streamUrl(
                  _resolver.mediaKey(item),
                  source.url,
                  source.headers,
                )
              : source.url);
    } else if (proxy == null) {
      streamUrl = source.url;
    } else {
      // 有本地服务就让播放器只连 127.0.0.1：取链、防盗链头、边播边存都在服务端。
      // 缓存键按实际取链来源（兜底/跨来源时可能不是首选来源）+ 实际档位。
      final keySource = _resolver.sourceByIdentity(item, source.sourceIdentity);
      streamUrl = proxy.streamUrl(
        _resolver.mediaKey(item, null, keySource, source.quality),
        source.url,
        source.headers,
      );
    }
    // 封面只接受 http(s)：data: 内联图与本地路径交给系统媒体控件会取不到。
    final coverUri = isRemoteHttpUrl(item.artwork)
        ? Uri.tryParse(cachedArtworkUrl(item.artwork))
        : null;
    // CUE 分轨区间：交给 mpv 的 start/end 属性裁剪播放范围。
    final start = source.startMs > 0
        ? Duration(milliseconds: source.startMs)
        : null;
    final end = source.endMs != null
        ? Duration(milliseconds: source.endMs!)
        : null;
    await player.open(
      streamUrl,
      headers: (proxy == null && !isLocalFile) ? source.headers : null,
      start: start,
      end: end,
      meta: MediaMeta(
        id: item.identity.isNotEmpty ? item.identity : source.url,
        title: item.title.isEmpty ? '未知歌曲' : item.title,
        artist: item.artist,
        album: item.album,
        artUri: coverUri,
        duration: item.duration,
      ),
    );
  }

  /// 把本地音乐库来源同步进内存中的队列与当前曲目。
  ///
  /// 归档服务把本地来源写进数据库后回调这里：内存里的 `Track` 还是归档前
  /// 的旧对象（没有本地来源），不同步的话下次重播/自动切歌还会按远端地址
  /// 重新下载一遍，再触发一次归档。
  ///
  /// 匹配规则：同一本地 id 或同一 identity（播放中的曲目可能是入库前的
  /// 未关联对象，`id == null`，只能按 identity 对上）。
  void _syncLocalSource(String cacheKey, Track updated) {
    final trackId = updated.id;
    final identity = updated.identity;
    if (trackId == null || identity.isEmpty) return;
    bool matches(Track item) =>
        item.id == trackId || (item.id == null && item.identity == identity);

    _ref.read(playQueueProvider.notifier).replaceWhere(matches, (_) => updated);
    final current = _ref.read(nowPlayingProvider);
    if (current != null && matches(current)) {
      _ref.read(nowPlayingProvider.notifier).set(updated);
    }
  }

  /// 播放时把未入库曲目关联到媒体库，并回写队列与当前曲目。
  Future<void> _linkCurrentToLibrary(Track item, int generation) async {
    try {
      final repo = await _ref.read(trackLibraryRepositoryProvider.future);
      final saved = await QueueLibraryLinker(repo).ensureSaved(item);
      if (saved == null) return;
      if (_gen.isStale(generation)) return;
      // 回写队列中的同一首曲目。
      _ref
          .read(playQueueProvider.notifier)
          .replaceWhere(
            (queued) => queued.id == null && queued.identity == item.identity,
            (_) => saved,
          );
      // 回写当前曲目（用户已切歌则不覆盖）。
      final current = _ref.read(nowPlayingProvider);
      if (current != null &&
          current.id == null &&
          current.identity == item.identity) {
        _ref.read(nowPlayingProvider.notifier).set(saved);
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '播放曲目入库失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 入队时关联媒体库（只查不写）。
  Future<List<Track>> _linkQueueItems(List<Track> items) async {
    try {
      final repo = await _ref.read(trackLibraryRepositoryProvider.future);
      return await QueueLibraryLinker(repo).link(items);
    } catch (_) {
      return items;
    }
  }

  /// 播放器 / 队列比较用的稳定键：来源 identity，无来源时退回标题。
  ///
  /// 入库前后 `Track.id` 会从 null 变成本地 id，不能用它判断「是不是同一首」。
  static String _playerKeyOf(Track item) {
    final identity = item.identity;
    if (identity.isNotEmpty) return identity;
    return '${item.pluginId ?? ''}:${item.id ?? item.title}';
  }

  /// 把「真正开始播放」通知给来源插件，用于平台侧的最近收听/播放历史。
  Future<void> _reportPlay(Track item) async {
    // 本地音乐库来源没有对应的真实插件，跳过。
    final pluginId = item.pluginId ?? '';
    if (pluginId.isEmpty || pluginId == kLocalPluginId) return;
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

  // 内容获取委托给插件内容服务。
  //
  // 这些方法本身与播放无关（只是「向插件要内容」），实现已移到
  // `features/plugins/application/plugin_content_service.dart`。
  // 这里保留同名转发，是为了让既有调用方不必同时改 import 与调用点。
  PluginContentService get _content => PluginContentService(_ref);

  /// 获取歌词（原文 + 翻译）。
  Future<LyricDoc?> fetchLyric(
    Track item, {
    String? preferredSourceId,
    LyricCandidate? pickedCandidate,
  }) => _content.fetchLyric(
    item,
    preferredSourceId: preferredSourceId,
    pickedCandidate: pickedCandidate,
  );

  /// 当前曲目可用的歌词来源（供来源选择 UI）。
  Future<List<LyricSourceOption>> listLyricSources(Track item) =>
      _content.listLyricSources(item);

  /// 按关键词搜索歌词版本（供「选择歌词」弹窗）。
  Future<List<LyricCandidate>> searchLyricCandidates(
    Track item, {
    required String keyword,
    String? pluginId,
  }) => _content.searchLyricCandidates(
    item,
    keyword: keyword,
    pluginId: pluginId,
  );

  /// 可用于歌词搜索的插件（供弹窗的插件切换）。
  Future<List<PluginRecord>> listLyricSearchPlugins(Track item) =>
      _content.listLyricSearchPlugins(item);

  /// 单曲详情（来源插件实现了 getMusicInfo 才有值）。
  Future<Track?> fetchMusicInfo(Track item) => _content.fetchMusicInfo(item);

  /// 评论列表（来源插件实现了 getMusicComments 才有值）。
  Future<({List<Comment> data, bool isEnd})> fetchMusicComments(
    Track item, {
    int page = 1,
    String sort = 'hot',
  }) => _content.fetchMusicComments(item, page: page, sort: sort);

  /// 导入分享链接（歌单/单曲），依次尝试支持导入的插件。
  Future<List<Track>> importShared(String url) => _content.importShared(url);

  /// 推荐歌单标签。
  Future<List<MediaItem>> fetchRecommendSheetTags(PluginRecord plugin) =>
      _content.fetchRecommendSheetTags(plugin);

  /// 按标签分页获取推荐歌单。
  Future<({List<MediaItem> data, bool isEnd})> fetchRecommendSheets(
    PluginRecord plugin,
    MediaItem tag, {
    int page = 1,
  }) => _content.fetchRecommendSheets(plugin, tag, page: page);

  /// 歌单详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> fetchSheetSongs(
    PluginRecord plugin,
    MediaItem sheet, {
    int page = 1,
  }) => _content.fetchSheetSongs(plugin, sheet, page: page);

  /// 歌手作品（单曲 / 专辑）。
  Future<({List<Object> data, bool isEnd})> fetchArtistWorks(
    PluginRecord plugin,
    MediaItem artist, {
    int page = 1,
    String type = 'music',
  }) => _content.fetchArtistWorks(plugin, artist, page: page, type: type);

  /// 专辑详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> fetchAlbumSongs(
    PluginRecord plugin,
    MediaItem album, {
    int page = 1,
  }) => _content.fetchAlbumSongs(plugin, album, page: page);

  bool _canProxy(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && (uri.isScheme('http') || uri.isScheme('https'));
  }

  /// 一首歌的稳定缓存键：来源插件 + 曲目 id + 音质。
  ///
  /// 播放地址会变（带签名），但同一首歌应复用同一份链接缓存与音频缓存。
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
          _resolver.mediaKey(item),
          item: item,
          quality: _ref.read(audioQualityProvider).musicFreeValue,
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

  /// 从列表的某一首开始播放：替换队列并定位。
  Future<void> playFromList(List<Track> items, int index) async {
    if (items.isEmpty) return;
    final linked = await _linkQueueItems(items);
    final queue = _ref.read(playQueueProvider.notifier);
    queue.setAll(linked, index: index);
    try {
      await playItem(linked[index.clamp(0, linked.length - 1)]);
    } catch (_) {
      // 错误已在 playItem 内提示，这里吞掉避免 UI 抛未捕获异常。
    }
  }

  /// 播放全部：替换队列并从第一首开始。
  Future<void> playAll(List<Track> items) => playFromList(items, 0);

  /// 随机播放：打乱后从第一首开始。
  Future<void> shufflePlay(List<Track> items) async {
    if (items.isEmpty) return;
    final linked = await _linkQueueItems(items);
    final queue = _ref.read(playQueueProvider.notifier);
    queue.setAll(linked);
    queue.shuffle();
    final shuffled = _ref.read(playQueueProvider);
    if (shuffled.isEmpty) return;
    // shuffle() 会保持「原来正在播放的那首」的索引，但这里要播的是打乱后的
    // 第一首。不对齐索引的话，队列高亮与 skip 的起点都会错位。
    queue.jumpTo(0);
    await safePlay(shuffled.first);
  }

  /// 加入队列末尾（不打断当前播放）。
  void enqueue(List<Track> items) {
    if (items.isEmpty) return;
    _ref.read(playQueueProvider.notifier).appendAll(items);
    unawaited(_linkAppended(items, append: true));
    _toast('已加入播放队列（${items.length} 首）');
  }

  /// 入队后异步关联媒体库，命中则替换队列项。
  Future<void> _linkAppended(List<Track> items, {required bool append}) async {
    final linked = await _linkQueueItems(items);
    if (linked.isEmpty) return;
    final identities = {for (final t in items) t.identity};
    _ref.read(playQueueProvider.notifier).replaceWhere(
      (queued) => queued.id == null && identities.contains(queued.identity),
      (queued) {
        final hit = linked.where((t) => t.identity == queued.identity);
        return hit.isEmpty ? queued : hit.first;
      },
    );
  }

  /// 设为下一首播放。
  void playNext(List<Track> items) {
    if (items.isEmpty) return;
    _ref.read(playQueueProvider.notifier).insertNext(items);
    unawaited(_linkAppended(items, append: false));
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
    final currentId = _playerKeyOf(target);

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
        _gen.invalidate();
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
    // safePlay 内部会自增代次；若期间用户又点了别的歌，这里不应再把旧曲的
    // 恢复位置 seek 到新曲上——只有引擎确实加载的仍是目标曲才续播。
    if (resumeAt != null && player.hasLoaded(currentId)) {
      // 先等链路流出数据再 seek。seek 会带 Range 请求走代理那条「必须等上游
      // 响应头才能回 206」的分支，冷启动时上游还在 TLS 握手，mpv 等不到就报
      // `Failed to open`。等数据到了再 seek，Range 请求打在已经热起来的连接上。
      // 等不到（超时）也照常 seek：宁可冒一次失败，也不能让续播永远不生效。
      await player.waitUntilReady();
      if (!player.hasLoaded(currentId)) return;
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

  /// 播放完成（引擎事件或位置兜底）：先判「是否真的播完」，再决定切歌。
  ///
  /// **为什么不能直接切歌**：mpv 用 `eof-reached` 判完成，CDN 把流提前截断
  /// （HTTP 200 但内容不完整）时同样会认为 EOF 到达，与正常播完无法区分。
  /// 不判比例就切歌，用户看到的是「歌没放完直接跳了」，而且不会去换链重试。
  ///
  /// 判据（[PlaybackCompleted.looksTruncated]）：
  /// - 时长已知且已播不足 [kTruncatedPlayRatio] → 视为流中断，走失败恢复；
  /// - 时长未知 → 当作正常播完（没有依据就不要拦，误伤正常播放更贵）。
  void _onPlaybackCompleted(PlaybackCompleted event) {
    final item = _ref.read(nowPlayingProvider);
    if (item != null && event.looksTruncated) {
      AppLogger.instance.warn(
        LogModule.playback,
        '播放提前结束，按流中断处理',
        fields: {
          ..._resolver.trackFields(item),
          'position': event.position.toString(),
          'duration': event.duration.toString(),
          'ratio': event.playedRatio?.toStringAsFixed(2) ?? '未知',
          'viaFallback': '${event.viaFallback}',
        },
      );
      // 截断流可能已按「收满声明长度」被归档成正式缓存（例如上游把
      // 完整长度给成 30 秒试听，或 CDN 截断但 Content-Length 也跟着截断）。
      // 按 cacheKey 清掉这份缓存，避免下次播放直接命中坏文件；用事件所属
      // 曲目的键定位，旧曲迟到的完成事件不会误删新曲。
      unawaited(
        MediaProxyServer.instance?.evictAudio(_resolver.mediaKey(item)),
      );
      // 不进自动连播：交给失败恢复换链重试，并保留「这首没播完」的事实。
      _reportPlayFailure(
        item,
        '播放流提前结束（${_percent(event.playedRatio)}）',
        auto: true,
      );
      return;
    }
    // 正常播完：先看睡眠定时器是否在等「播完当前曲」。
    //
    // 放在切歌之前：消费后应停在这里，而不是又开下一首。
    if (_ref.read(sleepTimerProvider.notifier).consumeEndOfTrackWait()) {
      AppLogger.instance.info(
        LogModule.playback,
        '睡眠定时器：当前曲已播完，暂停',
        fields: item == null ? const {} : _resolver.trackFields(item),
      );
      return;
    }
    unawaited(_playNextOnComplete());
  }

  static String _percent(double? ratio) =>
      ratio == null ? '未知进度' : '${(ratio * 100).round()}%';

  /// 代理报「连续取链失败已达上限」后停止播放。
  ///
  /// **计数不在播放器上**：取链（含兜底）整体在本地代理里完成，播放器拿到
  /// 的只是本地地址，它既不知道取链发生过、也无从判断失败了几首。代理在
  /// [_doResolveRemote] 里计数，到上限时回调到这里，由播放器负责停播与提示
  /// ——它才是认识音频引擎和 UI 的那一层。
  void _onResolveFailuresExhausted(int limit) {
    _skipAfterFailureTimer?.cancel();
    unawaited(_ref.read(audioPlayerProvider).pause());
    _toast('连续 $limit 首取链失败，已停止播放', isError: true);
    AppLogger.instance.error(
      LogModule.playback,
      '连续取链失败达到上限，停止播放',
      fields: {'limit': '$limit'},
    );
  }

  /// 播放失败后延迟多久才自动跳下一首（自愈预算用尽后）。
  static const Duration _failSkipDelay = Duration(seconds: 5);
  Timer? _skipAfterFailureTimer;

  /// 自愈会话：只保留最近一次失败的曲目，切歌或成功后作废。
  ///
  /// 用一个 token 而不是「比较 item.id」防重入：同一首失败后用户手动重播，
  /// 旧定时器不该把新的一次播放当成自己的。token 不同即代表会话已换代。
  Timer? _recoveryTimer;
  Object? _recoveryToken;
  final PlaybackRecoveryBudget _recoveryBudget = PlaybackRecoveryBudget();

  /// 取消进行中的自愈（切歌、成功播放、用户主动暂停时调用）。
  void _cancelRecovery() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryToken = null;
    _recoveryBudget.reset();
  }

  /// 确定的播放失败：open 抛异常、取链彻底失败、流提前截断等。
  ///
  /// **只处理确定失败**。mpv 的 error 日志流不参与判定——它把大量可恢复的
  /// 瞬时错误（首次 open 的 "Failed to open"、分片重试、上一遍播完的残留）
  /// 都按 error 报上来，据此停引擎会误伤正常播放。
  ///
  /// 失败按类型分流（见 [PlaybackFailureKind]）：
  /// - 断网：不跳歌、不消耗预算，等网络恢复事件再续播；
  /// - 瞬时失败：静默退避自愈（前台 1/2/4/8s，后台 30/60/120s）；
  /// - 鉴权/付费/不支持：保留常驻提示，**不**自动重试（换一百次也没用）；
  /// - 预算用尽：回到原来的「5 秒后跳下一首」。
  void _reportPlayFailure(
    Track item,
    String message, {
    bool auto = false,
    Object? error,
  }) {
    _markPlaybackFailed();
    // 代理负责连续失败计数（取链与兜底都在它那一层），这里只上报「这首
    // 确定没播出来」这个事实。计数到上限时由代理回调 [_onResolveFailuresExhausted]。
    if (auto) {
      MediaProxyServer.instance?.notePlaybackFailed(
        _resolver.mediaKey(item),
        auto: true,
      );
    }

    final online = _ref.read(networkStatusProvider).online;
    final kind = classifyPlaybackFailure(
      error: error ?? message,
      hasNetwork: online,
    );

    // 用户自己切走了：什么都不做（旧定时器也要清掉，别把新播放跳了）。
    if (kind == PlaybackFailureKind.userCanceled) {
      _cancelRecovery();
      return;
    }

    // 断网：不跳歌、不消耗预算，等网络恢复再续播同一首。
    if (kind == PlaybackFailureKind.networkUnavailable) {
      _awaitNetworkAndRetry(item);
      return;
    }

    // 鉴权 / 付费 / 不支持：保留常驻提示，不自动重试。
    if (kind.needsPersistentNotice) {
      _cancelRecovery();
      AppLogger.instance.error(
        LogModule.playback,
        '播放失败（不可自愈）',
        fields: {
          ..._resolver.trackFields(item),
          'plugin': item.pluginId ?? '未知',
          'kind': kind.name,
          'reason': elide(message, max: 160),
        },
        exception: error,
      );
      _toast(_failureHint(kind, message), isError: true);
      return;
    }

    // 瞬时失败：先退避自愈同一首，预算用尽后才跳下一首。
    if (_recoveryBudget.exhausted) {
      _fallThroughToSkip(item, message, kind: kind);
      return;
    }

    if (kind.consumesBudget) _recoveryBudget.consume();
    final foreground = _ref.read(playbackForegroundProvider);
    final delay = _recoveryBudget.nextDelay(foreground: foreground);
    if (delay == null) {
      _fallThroughToSkip(item, message, kind: kind);
      return;
    }

    final token = Object();
    _recoveryToken = token;
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(delay, () {
      if (!identical(_recoveryToken, token)) return;
      _recoveryToken = null;
      // 用户已经切歌或暂停：不再续播旧曲。
      if (_ref.read(nowPlayingProvider)?.identity != item.identity) return;
      if (_ref.read(audioPlayerProvider).userPaused) return;
      AppLogger.instance.info(
        LogModule.playback,
        '失败自愈：重试同一首',
        fields: {
          ..._resolver.trackFields(item),
          'kind': kind.name,
          'attempt': '${_recoveryBudget.attempts}',
          'delayMs': '${delay.inMilliseconds}',
          'foreground': '$foreground',
        },
      );
      unawaited(safePlay(item, auto: auto));
    });

    AppLogger.instance.warn(
      LogModule.playback,
      '播放失败，进入自愈退避',
      fields: {
        ..._resolver.trackFields(item),
        'plugin': item.pluginId ?? '未知',
        'kind': kind.name,
        'reason': elide(message, max: 160),
        'retryAfterMs': '${delay.inMilliseconds}',
        'attempt': '${_recoveryBudget.attempts}',
      },
    );
  }

  /// 预算用尽或不可自愈：回到「提示 + 延迟跳下一首」。
  void _fallThroughToSkip(
    Track item,
    String message, {
    required PlaybackFailureKind kind,
  }) {
    _cancelRecovery();
    AppLogger.instance.error(
      LogModule.playback,
      '播放失败，稍后自动跳下一首',
      fields: {
        ..._resolver.trackFields(item),
        'plugin': item.pluginId ?? '未知',
        'kind': kind.name,
        'reason': elide(message, max: 160),
        'retryAfter': '${_failSkipDelay.inSeconds}s',
      },
    );
    _toast('播放失败: $message，${_failSkipDelay.inSeconds} 秒后跳下一首', isError: true);
    final items = _ref.read(playQueueProvider);
    if (items.length <= 1) return;
    _skipAfterFailureTimer?.cancel();
    _skipAfterFailureTimer = Timer(_failSkipDelay, () {
      final current = _ref.read(nowPlayingProvider);
      if (current?.identity != item.identity) return;
      if (_ref.read(audioPlayerProvider).userPaused) return;
      skip(next: true, auto: true);
    });
  }

  /// 断网：只提示一次，等网络恢复事件再续播同一首。
  ///
  /// 不用定时器轮询：`connectivity_plus` 的恢复事件比任何轮询都及时，
  /// 且断网期间不该消耗任何预算。
  void _awaitNetworkAndRetry(Track item) {
    _cancelRecovery();
    _networkWaitTrackId = item.identity;
    _toast('网络已断开，恢复后自动继续播放', isError: true);
    AppLogger.instance.warn(
      LogModule.playback,
      '断网导致播放失败，等待网络恢复',
      fields: {..._resolver.trackFields(item)},
    );
    // 订阅只建一次；恢复时的续播由 [_onNetworkRecovered] 处理。
    _networkRecoverySub ??= _ref.listen(networkRecoveredProvider, (
      previous,
      next,
    ) {
      if (!next.hasValue) return;
      _onNetworkRecovered();
    });
  }

  /// 正在等网络恢复的曲目 id；null 表示不在等待。
  String? _networkWaitTrackId;

  ProviderSubscription<AsyncValue<void>>? _networkRecoverySub;

  /// 网络恢复：若确实在等待且用户没切走，续播同一首。
  void _onNetworkRecovered() {
    final waitingId = _networkWaitTrackId;
    if (waitingId == null) return;
    _networkWaitTrackId = null;
    final current = _ref.read(nowPlayingProvider);
    if (current == null || current.identity != waitingId) return;
    if (_ref.read(audioPlayerProvider).userPaused) return;
    AppLogger.instance.info(
      LogModule.playback,
      '网络恢复，续播',
      fields: {..._resolver.trackFields(current)},
    );
    unawaited(safePlay(current, auto: true));
  }

  /// 不可自愈失败的用户可读提示。
  static String _failureHint(PlaybackFailureKind kind, String message) {
    return switch (kind) {
      PlaybackFailureKind.authRequired => '需要登录或登录已过期，请到插件设置里重新登录',
      PlaybackFailureKind.paidContent => '这首歌需要付费或会员，无法播放',
      PlaybackFailureKind.unsupported => '当前插件不支持播放这首歌',
      _ => '播放失败: $message',
    };
  }

  /// 本次播放确定失败：回滚乐观播放态，并在控件上展示失败文案。
  void _markPlaybackFailed() {
    // 回滚图标 + 停掉引擎。
    //
    // 只回滚图标不够：切歌时引擎里可能还留着上一首（新曲没加载成功），
    // 不停就会「按钮显示暂停、耳机里还在放上一首」。
    _ref.read(playbackIntentProvider.notifier).clear();
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.failed);
    unawaited(_ref.read(audioPlayerProvider).stop());
  }

  Future<void> safePlay(Track item, {bool auto = false}) async {
    try {
      await playItem(item, auto: auto);
    } catch (_) {
      // 失败提示已在 playItem 内给出，这里只负责不让异常继续外抛。
    }
  }

  /// 切换当前曲目的播放来源并重新播放。
  ///
  /// 流程（对应 `docs/local-library-plan.md` §6.2）：
  /// 1. 把目标来源排到最前（`track_sources.priority`）；
  /// 2. 失效新旧来源的链接缓存与音频缓存；
  /// 3. 用更新后的曲目重新取链并播放。
  ///
  /// 返回 true 表示切换成功（不代表播放成功——播放失败会走常规失败提示）。
  Future<bool> switchSource(Track item, String identity) async {
    if (item.trackSources.length < 2) return false;
    if (item.identity == identity) return false;

    final trackId = item.id;
    if (trackId == null) return false;

    final repo = await _ref.read(trackLibraryRepositoryProvider.future);
    final changed = await repo.selectSource(trackId, identity);
    if (!changed) return false;

    final updated = await repo.loadTrack(trackId);
    if (updated == null) return false;

    final previousSource = item.primarySource;
    final nextSource = updated.primarySource;
    // 新旧来源的缓存键必须分别失效：共用旧键会继续命中已经过期的地址。
    for (final source in [previousSource, nextSource]) {
      if (source == null) continue;
      final key = _resolver.mediaKey(item, null, source);
      MediaLinkCache.instance?.remove(key);
      await MediaProxyServer.instance?.evictAudio(key);
    }

    // 用更新后的曲目对象重播；队列里的引用会在下一轮刷新时同步。
    _ref.read(nowPlayingProvider.notifier).set(updated);
    await safePlay(updated);
    AppLogger.instance.info(
      LogModule.playback,
      '已切换播放来源',
      fields: {
        ..._resolver.trackFields(updated),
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
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return false;

    final player = _ref.read(audioPlayerProvider);
    final position = player.position;
    final cacheKey = _resolver.mediaKey(item);
    // 先淘汰可能已失效的缓存链接，确保真正重新请求音源。
    MediaLinkCache.instance?.remove(cacheKey);

    final generation = _gen.start();
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.resolving);

    void reportStage(PlaybackStage stage) {
      if (_gen.isStale(generation)) return;
      _ref.read(playbackStageProvider.notifier).set(stage);
    }

    final proxy = MediaProxyServer.instance;
    final viaProxy = proxy != null && _canProxyTrack(item);

    // 本地音乐库归档文件：刷新就是重新用本地地址打开（文件缺失才走取链）。
    final localUrl = _localSourceUrl(item, proxy);
    // 文件源来源：刷新同样是重新构造 `/filesrc` 地址（文件源不涉及取链缓存）。
    final fileSource = _fileSourceResolved(item, proxy);
    ResolvedSource source;
    if (localUrl != null) {
      source = ResolvedSource(localUrl);
    } else if (fileSource != null) {
      source = fileSource;
    } else if (viaProxy) {
      // 与正常播放走同一条路径：一次 open 虚拟地址，取链在代理内部完成。
      // 刷新后依然边播边存、依然能在下次直接命中本地缓存。
      source = ResolvedSource(
        proxy.registerTrack(
          cacheKey,
          item: item,
          quality: _ref.read(audioQualityProvider).musicFreeValue,
        ),
      );
    } else {
      final PluginRepository repo;
      try {
        repo = await _ref.read(pluginRepositoryProvider.future);
      } catch (e) {
        if (_gen.isStale(generation)) return false;
        // 回滚 busy，并把失败提示给用户；不能把异常抛给未捕获区
        // （player_screen 的「刷新」按钮没有 catch）。
        _markPlaybackFailed();
        _toast('刷新播放链接失败: ${item.title}（插件仓库不可用）', isError: true);
        AppLogger.instance.error(
          LogModule.playback,
          '刷新时插件仓库初始化失败',
          fields: {..._resolver.trackFields(item), 'kind': describeError(e)},
          exception: e,
        );
        return false;
      }
      try {
        source = await _resolver.resolve(
          repo,
          item,
          forceRefresh: true,
          onStage: reportStage,
        );
      } catch (e) {
        if (_gen.isStale(generation)) return false;
        _markPlaybackFailed();
        _toast('刷新播放链接失败: ${item.title}（$e）', isError: true);
        return false;
      }
      if (_gen.isStale(generation)) return false;
    }

    try {
      // 刷新 = open（位置归零）→ seek 回原位置。中间那段零位置采样必须拦：
      // 提前开启抑制，避免进度条闪回 0:00、歌词滚回开头。
      final willResume = position > Duration.zero;
      if (willResume) player.expectSeekTo(position);
      await _openSource(item, source);
      if (_gen.isStale(generation)) return false;
      // 尽量回到刷新前的位置；接近结尾则从头开始。
      final total = item.duration;
      if (willResume &&
          total != null &&
          position < total - const Duration(seconds: 2)) {
        await player.seek(position);
      } else if (willResume) {
        // 接近结尾：确实要从头开始，解除抑制让位置正常发布。
        player.clearSeekExpectation();
      }
      _ref.read(playbackStageProvider.notifier).reset();
      _toast('已刷新播放链接');
      return true;
    } catch (e) {
      if (_gen.isStale(generation)) return false;
      player.clearSeekExpectation();
      // 手动刷新不是自动连播，不计入连续失败。
      _reportPlayFailure(item, '$e');
      return false;
    }
  }

  void _toast(String message, {bool isError = false}) {
    // 底部有播放胶囊，提示统一走顶部浮层。
    if (isError) {
      TopToast.error(message);
    } else {
      TopToast.info(message);
    }
  }

  // ---------------------------------------------------------------------------
  // 本地代理回调：取链与兜底下沉到代理层后，由这里提供实现
  // ---------------------------------------------------------------------------

  /// 代理需要取链时调用：复用 [_resolveUrl]，把阶段/插件名回报给代理。
  Future<ProxiedSource?> resolveForProxy(
    Track item,
    String quality, {
    required void Function(MediaResolveProgress progress) onProgress,
  }) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    try {
      final ownerId = item.pluginId;
      final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
      final source = await _resolver.resolve(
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
        source.quality,
      );
    } catch (e) {
      AppLogger.instance.error(
        LogModule.resolve,
        '代理取链最终失败',
        fields: {..._resolver.trackFields(item), 'kind': describeError(e)},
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
    if (_resolver.mediaKey(item) != cacheKey) return;
    final stages = _ref.read(playbackStageProvider.notifier);
    if (!stages.acceptProgress()) return;
    switch (progress) {
      case CacheFileProgress():
        stages.set(PlaybackStage.cacheFile);
      case CacheLinkProgress():
        stages.set(PlaybackStage.cacheLink);
      case LinkExpiredProgress():
        stages.set(PlaybackStage.linkExpired);
      case ResolveFailedProgress():
        // 失败由播放器的确定失败路径统一收尾（它还要停引擎、回滚图标），
        // 这里只把文案切过去，不重复做收尾动作。
        stages.set(PlaybackStage.failed);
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
    }
  }

  /// 代理发现播放链接已过期：淘汰缓存，让播放器重新请求（代理会重新取链）。
  ///
  /// 必须按回调带来的 [cacheKey] 定位曲目：旧曲的请求可能在新歌开始后才
  /// 迟到上报，用「当前曲目」的键去删会误伤新曲的链接缓存。
  void _handleLinkExpired(String? cacheKey, String cacheId) {
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return;
    final currentKey = _resolver.mediaKey(item);
    // streamUrl 路径没有 cacheKey，只能退回到「仅当确实是当前曲目时才处理」。
    final key = cacheKey ?? currentKey;
    if (key != currentKey) return;
    MediaLinkCache.instance?.remove(key);
    _ref.read(playbackStageProvider.notifier).set(PlaybackStage.linkExpired);
    AppLogger.instance.warn(
      LogModule.proxy,
      '播放链接已过期，淘汰缓存后重新取链',
      fields: {'cacheId': cacheId, ..._resolver.trackFields(item)},
    );
  }

  /// 解析播放地址：**先来源插件自带取链 → 失败再按音源 key 找其它插件兜底**。
  ///
  /// 兜底只在目标插件开启了「允许被兜底调用」时参与；全部失败统一报
  /// 「无法获取有效的播放链接」。

  /// 引擎确认本曲真的出声了（位置从 0 推进到非零）。
  ///
  /// 这是「连续失败计数归零」的唯一依据。不能用 `open()` 返回、也不能用
  /// `playing == true`：两者在 mpv 根本没拉流时同样成立，拿它们当成功会让
  /// 「一直失败却永远攒不到上限」。
  void _onPlaybackAdvanced() {
    final item = _ref.read(nowPlayingProvider);
    if (item == null) return;
    MediaProxyServer.instance?.notePlaybackSucceeded(
      _resolver.mediaKey(item),
      auto: true,
    );
    _ref.read(playbackStageProvider.notifier).reset();
    // 位置真的推进了才向来源插件上报播放（可选能力，失败静默）。
    // 放在 open() 之后太早：命令发出不等于出声。
    unawaited(_reportPlay(item));
  }
}

final playerActionsProvider = Provider<PlayerActions>((ref) {
  final actions = PlayerActions(ref);
  final player = ref.read(audioPlayerProvider);
  // 播放完成后按播放模式自动切歌。先判断是否「流被截断」——
  // CDN 提前关闭连接时 mpv 也会认为 EOF 到达（eof-reached），把它当正常
  // 播完会表现为「歌没放完就跳下一首」，且不触发换链重试。
  player.onPlaybackCompleted = actions._onPlaybackCompleted;
  // 解码/网络错误**不订阅**：mpv 的 error 日志里混着大量可恢复的瞬时错误
  // （首次 open 的 "Failed to open"、分片重试、上一遍播完的残留），据此停
  // 引擎会误伤正常播放（单曲循环第二遍播 2 秒被停就是这个原因）。
  // 确定的失败由 open() 抛异常走 _reportPlayFailure，不依赖日志猜测。
  // 系统通知栏 / 锁屏 / 蓝牙耳机 的上一首、下一首。
  player.skipCallback = (next) {
    actions.skip(next: next);
  };
  // 「真的出声了」以位置推进为准，用于让代理的连续失败计数归零。
  player.onPlaybackAdvanced = actions._onPlaybackAdvanced;

  // 把「取链 + 兜底」注入本地代理：播放器只拿虚拟路径，代理自己决定
  // 用本地缓存、链接缓存还是现取链。
  final proxy = MediaProxyServer.instance;
  if (proxy != null) {
    proxy.trackResolver = actions.resolveForProxy;
    proxy.onResolveProgress = actions._reportResolveProgress;
    proxy.onLinkExpired = actions._handleLinkExpired;
    // 连续取链失败：计数在代理里，阈值来自用户设置，停播动作回到播放器。
    proxy.consecutiveFailureLimit = ref
        .read(consecutiveFailureLimitProvider)
        .value;
    proxy.onResolveFailuresExhausted = actions._onResolveFailuresExhausted;
    proxy.onAudioArchived = actions._syncLocalSource;
    ref.listen(consecutiveFailureLimitProvider, (_, next) {
      proxy.consecutiveFailureLimit = next.value;
    });
  }
  ref.onDispose(() {
    actions._skipAfterFailureTimer?.cancel();
  });
  return actions;
});
