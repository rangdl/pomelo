part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension ResolveTrackerExt on MediaProxyServer {
  /// 预解析播放链接（只取链、不拉流）。
  ///
  /// 冷启动首次播一首没缓存的歌时，播放器会立刻对代理地址发起 open，
  /// 而代理这时才开始向音源取链（含兜底，数秒）。mpv 等不到首个字节就
  /// 报 `Failed to open`——这正是「播放过一次之后，冷启动直接点播放失败、
  /// 第二次才正常」的原因（第二次链接已缓存，代理秒回）。
  ///
  /// 只提前取链，**不阻塞播放流程**：open 时若链接已就绪，代理可以立即响应；
  /// 没就绪也由代理在请求内继续取链。
  /// 失败不影响调用方：真正的错误由播放器那条路径上报。
  Future<void> prefetchAudio(String cacheKey) async {
    final track = _tracks[cacheKey];
    if (track == null) return;
    // 本地已有完整音频（或链接已缓存）时 open 本来就能秒回，不必再取链。
    if (_hasContentSync(_audioFile(_hash('audio:$cacheKey')))) return;
    if (_linkStore?.get(cacheKey) != null) return;
    try {
      await _resolveRemote(cacheKey, track: track);
    } catch (_) {
      // 取链失败：播放器随后自行请求时还会再试一次，这里静默。
    }
  }

  /// 通过上层注入的解析器取链；返回 null 表示彻底失败。
  Future<ProxiedSource?> _resolveRemote(
    String? cacheKey, {
    TrackRef? track,
  }) async {
    if (cacheKey == null) return null;
    // 单飞：播放前预解析与播放器自身的请求可能同时到达，同一个 key 只向
    // 音源要一次链，避免插件被并发调用、兜底链被重复走一遍。
    final running = _resolving[cacheKey];
    if (running != null) return running;
    final future = _doResolveRemote(cacheKey, track: track);
    _resolving[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_resolving[cacheKey], future)) _resolving.remove(cacheKey);
    }
  }

  Future<ProxiedSource?> _doResolveRemote(
    String cacheKey, {
    TrackRef? track,
  }) async {
    final ref = track ?? _tracks[cacheKey];
    final resolver = trackResolver;
    if (ref == null || resolver == null) return null;
    // 取链期间保住运行期上下文，避免长时间下载途中被其它曲目挤出。
    _rememberTrack(cacheKey, ref);
    try {
      final source = await resolver(
        ref.item,
        ref.quality,
        onProgress: (progress) => onResolveProgress?.call(cacheKey, progress),
      );
      if (source == null) {
        _noteResolveFailure(cacheKey, ref);
        return null;
      }
      _lastResolveErrors.remove(cacheKey);
      if (source.cacheable) {
        _linkStore?.put(cacheKey, source.url, source.headers);
      }
      // 取链成功与否完全由代理层判定：代理拿到链接、拿到上游可读响应流
      // 并返回给播放器，才算取链成功（见 [_markResolveSucceeded]）。
      // 这里只拿到链接，不能算——上游可能 404/过期/非音频。
      return source;
    } catch (e) {
      _lastResolveErrors[cacheKey] = e;
      AppLogger.instance.error(
        LogModule.proxy,
        '代理取链失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      _noteResolveFailure(cacheKey, ref);
      return null;
    }
  }

  /// 记一次取链失败。
  ///
  /// 只有「顺序播放自动切歌」才计入连续失败：用户手动点播失败是他自己的
  /// 操作结果，不该把整条队列停掉。同一首的多次取链（预解析、播放器请求、
  /// 链接过期重取）由 [ResolveFailureCounter] 去重，一首只算一次。
  void _noteResolveFailure(String cacheKey, TrackRef track) {
    if (!track.auto) return;
    _countFailure(cacheKey);
  }

  /// 记一次取链成功：代理拿到了播放链接，并且拿到了上游可读响应流
  /// （写入 `.part` 或已开始透传）。
  ///
  /// 语义是「取链成功」，不是「用户真的听到了声音」——播放器不再参与
  /// 取链失败计数，不需要等位置推进。
  void _markResolveSucceeded(String? cacheKey, {TrackRef? track}) {
    if (cacheKey == null || cacheKey.isEmpty) return;
    final ref = track ?? _tracks[cacheKey];
    if (ref == null || !ref.auto) return;
    resolveFailures.success();
  }

  void _countFailure(String cacheKey) {
    final counted = resolveFailures.failure(cacheKey);
    final limit = consecutiveFailureLimit;
    // 0 = 失败即停（不再往后跳）；否则攒够 limit 首才停。
    final stopAt = limit == 0 ? 1 : limit;
    if (counted < stopAt) return;
    resolveFailures.reset();
    AppLogger.instance.error(
      LogModule.proxy,
      '连续取链失败达到上限',
      fields: {'count': '$counted', 'limit': '$limit'},
    );
    onResolveFailuresExhausted?.call(limit);
  }

  /// 上报一次进度；[cacheKey] 为空（老式直连路径）时不上报。
  void _reportProgress(String? cacheKey, MediaResolveProgress progress) {
    if (cacheKey == null || cacheKey.isEmpty) return;
    onResolveProgress?.call(cacheKey, progress);
  }
}
