part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension AudioStreamHandlerExt on MediaProxyServer {
  /// 给音频响应补上 DLNA 传输头（UPnP AV 渲染器常用）。
  ///
  /// `transferMode.dlna.org: Streaming` 告诉渲染器按流式播放（允许 Range）；
  /// `contentFeatures.dlna.org` 声明支持时间定位与 Range（OP=01）。
  /// 普通播放器会忽略这些头，补上不影响本地播放。
  /// 同时写入统一的时长头（见 [_applyDurationHeaders]）。
  void _applyDlnaHeaders(HttpResponse response, {Duration? duration}) {
    response.headers.set('transferMode.dlna.org', 'Streaming');
    response.headers.set(
      'contentFeatures.dlna.org',
      'DLNA.ORG_OP=01;DLNA.ORG_CI=0;'
          'DLNA.ORG_FLAGS=01700000000000000000000000000000',
    );
    _applyDurationHeaders(response, duration);
  }

  /// 写入统一时长头：`Content-Duration`（秒，可带小数），同时给
  /// UPnP/DLNA 常用的 `X-Content-Duration`。没有可用时长时不设。
  void _applyDurationHeaders(HttpResponse response, Duration? duration) {
    if (duration == null || duration <= Duration.zero) return;
    final text = _formatDurationSeconds(duration);
    response.headers.set('Content-Duration', text);
    response.headers.set('X-Content-Duration', text);
  }

  String _formatDurationSeconds(Duration duration) {
    final micros = duration.inMicroseconds;
    if (micros % Duration.microsecondsPerSecond == 0) {
      return '${duration.inSeconds}';
    }
    var text = (micros / Duration.microsecondsPerSecond).toStringAsFixed(3);
    text = text.replaceFirst(RegExp(r'0+$'), '');
    if (text.endsWith('.')) text = text.substring(0, text.length - 1);
    return text;
  }

  /// 取某个缓存条目的音频时长：缓存索引解析值优先，其次内存补探测缓存，
  /// 最后用请求携带 / 运行期上下文里的声明时长兜底。
  Duration? _durationForCache(RemoteEntry entry, String? cacheKey) {
    final indexed = _cacheIndex?.durationOf(entry.cacheId);
    if (indexed != null) return indexed;
    final memo = _probedDurations[entry.cacheId];
    if (memo != null) return memo;
    final declared = entry.track?.item.duration ?? _durationForKey(cacheKey);
    if (declared != null && declared > Duration.zero) return declared;
    return null;
  }

  /// 按 cacheKey 取时长：缓存索引（`audio:<cacheKey>`）→ 补探测缓存 → 声明时长。
  Duration? _durationForKey(String? cacheKey) {
    if (cacheKey == null || cacheKey.isEmpty) return null;
    final cacheId = _hash('audio:$cacheKey');
    final indexed = _cacheIndex?.durationOf(cacheId);
    if (indexed != null) return indexed;
    final memo = _probedDurations[cacheId];
    if (memo != null) return memo;
    final declared = _tracks[cacheKey]?.item.duration;
    if (declared != null && declared > Duration.zero) return declared;
    return null;
  }

  /// 探测并记住某个缓存文件的时长（单飞 + 内存缓存，避免重复读盘）。
  ///
  /// 只读容器头 / 尾字节，不整文件读入；失败返回 null，不抛异常。
  Future<Duration?> _probeAndRememberDuration(String key, File file) {
    final memo = _probedDurations[key];
    if (memo != null) return Future<Duration?>.value(memo);
    final running = _durationProbeFutures[key];
    if (running != null) return running;
    final future = () async {
      try {
        final probed = await probeAudioDuration(file);
        if (probed != null && probed > Duration.zero) {
          _probedDurations[key] = probed;
          return probed;
        }
        return null;
      } catch (_) {
        return null;
      } finally {
        _durationProbeFutures.remove(key);
      }
    }();
    _durationProbeFutures[key] = future;
    return future;
  }

  /// 本地音乐库归档文件的时长：优先探测容器，失败时用声明时长兜底。
  Future<Duration?> _durationForLocalFile(File file, String? cacheKey) async {
    final probed = await _probeAndRememberDuration('local:${file.path}', file);
    if (probed != null) return probed;
    if (cacheKey != null && cacheKey.isNotEmpty) {
      final declared = _tracks[cacheKey]?.item.duration;
      if (declared != null && declared > Duration.zero) return declared;
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // 请求处理
  // -------------------------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      // 统一入口：`/<secret>/media?type=...`。首段必须是随机口令，
      // 否则视为未授权访问（用 404 不泄露服务存在）。
      if (segments.length < 2 ||
          segments[0] != _secret ||
          segments[1] != 'media') {
        respondNotFound(request);
        return;
      }
      _pruneRuntimeState();
      final params = request.uri.queryParameters;
      final type = params['type'] ?? '';
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final watch = Stopwatch()..start();
      final entry = await _resolveEntry(params, type, request);
      if (entry == null) return;
      final cacheKey = entry.cacheKey;
      final isAudio =
          type == 'track' ||
          type == 'library' ||
          type == 'direct' ||
          type == 'local' ||
          type == 'filesrc';
      if (isAudio) {
        AppLogger.instance.info(
          LogModule.proxy,
          '收到音频请求',
          fields: {
            'type': type,
            'range': rangeHeader ?? '无',
            'cacheKey': cacheKey ?? '',
            'localOnly': '${entry.localOnly}',
          },
        );
      }
      try {
        if (type == 'cover') {
          await _serveCover(request, entry);
        } else {
          await _serveAudio(
            request,
            entry,
            localOnly: entry.localOnly,
            cacheKey: cacheKey,
          );
        }
      } finally {
        if (isAudio) {
          AppLogger.instance.info(
            LogModule.proxy,
            '音频请求处理结束',
            fields: {
              'type': type,
              'range': rangeHeader ?? '无',
              'status': '${request.response.statusCode}',
              'elapsedMs': '${watch.elapsedMilliseconds}',
            },
          );
        }
      }
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '媒体请求处理失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {
        // 客户端已断开，忽略。
      }
    }
  }

  /// 按 URL 里的资源信息当场构造条目；参数不合法或曲目无法还原时直接 404。
  ///
  /// 不再依赖内存登记表：已入库曲目按 `id` 查库，未入库按 `identity`
  /// 查当前播放上下文，封面 / 本地文件 / 文件源 / 直链都完全由 URL 决定。
  Future<RemoteEntry?> _resolveEntry(
    Map<String, String> params,
    String type,
    HttpRequest request,
  ) async {
    final cacheKeyParam = params['k'] ?? '';
    switch (type) {
      case 'track':
      case 'library':
        final cacheKey = cacheKeyParam.isNotEmpty
            ? cacheKeyParam
            : (params['id'] != null
                  ? '#${params['id']}'
                  : (params['identity'] ?? ''));
        if (cacheKey.isEmpty) {
          respondNotFound(request);
          return null;
        }
        final quality = params['q'] ?? 'standard';
        final auto = params['auto'] == '1';
        final track =
            _tracks[cacheKey]?.item ??
            await _lookupTrack(
              cacheKey: cacheKey,
              identity: params['identity'],
              trackId: int.tryParse(params['id'] ?? ''),
            );
        if (track != null) {
          _rememberTrack(
            cacheKey,
            TrackRef(item: track, quality: quality, auto: auto),
          );
        }
        final cacheId = _hash('audio:$cacheKey');
        // 覆盖指向的本地文件可能已被用户删除：失效即移除，回退到缓存 / 取链。
        final overridePath = _localOverrides[cacheKey];
        final localPath =
            overridePath != null &&
                overridePath.isNotEmpty &&
                _hasContentSync(File(overridePath))
            ? overridePath
            : null;
        if (overridePath != null && localPath == null) {
          _localOverrides.remove(cacheKey);
        }
        final hasCache = _hasContentSync(_audioFile(cacheId));
        if (track == null && localPath == null && !hasCache) {
          AppLogger.instance.warn(
            LogModule.proxy,
            '代理请求无法还原曲目，返回 404',
            fields: {
              'type': type,
              'cacheKey': cacheKey,
              'identity': params['identity'] ?? '',
              'trackId': params['id'] ?? '',
            },
          );
          respondNotFound(request);
          return null;
        }
        return RemoteEntry(
          url: '',
          cacheId: cacheId,
          localOnly: localPath != null || track == null,
          cacheKey: cacheKey,
          localPath: localPath,
          track: _tracks[cacheKey],
        );
      case 'direct':
        final url = params['u'] ?? '';
        if (url.isEmpty) {
          respondNotFound(request);
          return null;
        }
        final cacheKey = cacheKeyParam.isNotEmpty ? cacheKeyParam : null;
        final cacheId = _hash('audio:${cacheKey ?? url}');
        return RemoteEntry(
          url: url,
          headers: MediaProxyServer._decodeHeaders(params['h']),
          cacheId: cacheId,
          cacheKey: cacheKey,
          // 直链有远端地址可回源，缓存被淘汰后应重新下载，不能按纯本地条目 404。
          localOnly: false,
          track: cacheKey == null ? null : _tracks[cacheKey],
        );
      case 'local':
        final path = params['path'] ?? '';
        if (path.isEmpty) {
          respondNotFound(request);
          return null;
        }
        return RemoteEntry(
          url: '',
          cacheId: _hash('localfile:$path'),
          localOnly: true,
          localPath: path,
        );
      case 'filesrc':
        final fileSourceId = int.tryParse(params['src'] ?? '');
        final path = params['path'] ?? '';
        if (fileSourceId == null || path.isEmpty) {
          respondNotFound(request);
          return null;
        }
        final cacheKey = cacheKeyParam.isNotEmpty ? cacheKeyParam : null;
        return RemoteEntry(
          url: '',
          cacheId: _hash('filesrc:${cacheKey ?? '$fileSourceId:$path'}'),
          cacheKey: cacheKey,
          fileSourceId: fileSourceId,
          filePath: path,
          startMs: int.tryParse(params['start'] ?? '') ?? 0,
          endMs: int.tryParse(params['end'] ?? ''),
          track: cacheKey == null ? null : _tracks[cacheKey],
        );
      case 'cover':
        final url = params['url'] ?? '';
        if (url.isEmpty) {
          respondNotFound(request);
          return null;
        }
        return RemoteEntry(url: url, cacheId: _hash('cover:$url'));
      default:
        respondNotFound(request);
        return null;
    }
  }

  /// 按音乐信息还原曲目：优先上层注入的查询（查库 / 当前播放上下文）。
  Future<Track?> _lookupTrack({
    required String cacheKey,
    String? identity,
    int? trackId,
  }) async {
    final lookup = trackLookup;
    if (lookup == null) return null;
    try {
      return await lookup(
        cacheKey: cacheKey,
        identity: (identity ?? '').isEmpty ? null : identity,
        trackId: trackId,
      );
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.proxy,
        '按音乐信息还原曲目失败',
        fields: {'cacheKey': cacheKey, 'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 处理音频请求：本地文件 → 独立缓存任务（从 `.part` 读 / 等）→ 兜底透传。
  ///
  /// [cacheKey] 非空表示是新式虚拟路径（播放器只知道这一条地址），
  /// 代理需要自己决定用缓存还是向音源取链。
  Future<void> _serveAudio(
    HttpRequest request,
    RemoteEntry entry, {
    bool localOnly = false,
    String? cacheKey,
  }) async {
    // 0) 文件源来源：交给注入的 FileSourceReader 按 Range 读取并转发。
    if (entry.isFileSource) {
      await _serveFileSource(request, entry, cacheKey);
      return;
    }
    // 0.1) 本地音乐库归档文件：直接读用户目录里的文件，不碰缓存与网络。
    final localPath = entry.localPath;
    if (localPath != null && localPath.isNotEmpty) {
      final localFile = File(localPath);
      if (await hasContent(
        localFile,
        minBytes: MediaProxyServer._minAudioBytes,
      )) {
        await _serveLocalFile(request, localFile, cacheKey);
        return;
      }
      AppLogger.instance.warn(
        LogModule.proxy,
        '本地音乐库文件不存在，返回 404',
        fields: {'cacheKey': cacheKey ?? '', 'path': localPath},
      );
      respondNotFound(request);
      return;
    }
    final file = _audioFile(entry.cacheId);
    // 1) 已完整落盘的音频：直接读盘，不碰网络也不取链。
    if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
      await _serveCachedFile(request, entry, file, cacheKey);
      return;
    }
    if (localOnly) {
      // 纯本地登记却找不到文件（被容量淘汰等）：让播放器走重新取链。
      AppLogger.instance.warn(
        LogModule.proxy,
        '本地登记却找不到音频文件，返回 404',
        fields: {'cacheKey': cacheKey ?? '', 'file': entry.cacheId},
      );
      respondNotFound(request);
      return;
    }

    // 2) 没有完整缓存：启动（或复用）独立缓存任务。播放器断开、切歌、
    // seek 都不影响任务；任务负责取链、下载、续传、归档。
    final task = _ensureCacheTask(entry.cacheId, cacheKey, entry);
    final rawRange = request.headers.value(HttpHeaders.rangeHeader)?.trim();
    final wholeFile =
        rawRange == null || rawRange.isEmpty || rawRange == 'bytes=0-';

    await task.waitForHeaders(timeout: MediaProxyServer._headersTimeout);
    // 任务可能已经完成并归档，优先读正式缓存。
    if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
      await _serveCachedFile(request, entry, file, cacheKey);
      return;
    }
    if (task.resolveFailed) {
      final auto = cacheKey == null
          ? false
          : (task.entry.track?.auto ?? _tracks[cacheKey]?.auto ?? false);
      _reportProgress(
        cacheKey,
        ResolveFailedProgress(error: task.resolveError, auto: auto),
      );
      respondNotFound(request);
      return;
    }
    if (task.linkExpired) {
      respondNotFound(request);
      return;
    }
    if (!task.headersReady) {
      // 上游不可缓存（非 200 / 非音频 / 太小）或任务提前失败：回退直通上游。
      final fallbackUrl = task.fallbackUrl;
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        await _proxyPassthrough(
          request,
          fallbackUrl,
          task.fallbackHeaders,
          rawRange,
          cacheKey: cacheKey,
        );
      } else {
        respondNotFound(request);
      }
      return;
    }

    final total = task.totalLength!;
    final contentType =
        task.contentType ?? guessAudioType(task.url ?? entry.url);

    if (wholeFile) {
      await _streamTaskToResponse(
        request,
        task,
        entry,
        file,
        cacheKey,
        contentType,
        total,
        rawRange,
      );
      return;
    }

    // 3) 非零 Range（seek / 读尾部元数据）：从缓存任务读对应区间；
    // 等缓存下到起点就边下边读，超时则回退上游透传（不写盘）。
    final range = parseRange(rawRange, total);
    if (range == null) {
      final response = request.response;
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
      await response.close();
      return;
    }
    final (start, end) = range;
    if (task.downloadedBytes <= start && !task.downloadDone) {
      await task.waitForBytes(
        start + 1,
        timeout: MediaProxyServer._rangeWaitTimeout,
      );
    }
    if (task.downloadedBytes > start) {
      if (await _servePartRange(
        request,
        task,
        file,
        start,
        end,
        total,
        contentType,
        cacheKey,
        entry,
        rawRange,
      )) {
        return;
      }
    }
    // 任务已完成：直接读正式缓存（可能已改名）。
    if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
      await _serveCachedFile(request, entry, file, cacheKey);
      return;
    }
    final fallbackUrl = task.url ?? task.fallbackUrl;
    if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
      await _proxyPassthrough(
        request,
        fallbackUrl,
        task.headers ?? task.fallbackHeaders,
        rawRange,
        cacheKey: cacheKey,
      );
    } else {
      respondNotFound(request);
    }
  }

  /// 读本地音乐库归档文件并响应（支持 Range）。
  Future<void> _serveLocalFile(
    HttpRequest request,
    File file,
    String? cacheKey,
  ) async {
    _reportProgress(cacheKey, const CacheFileProgress());
    final contentType =
        await _sniffAudioFile(file) ?? guessAudioType(file.path);
    final duration = await _durationForLocalFile(file, cacheKey);
    // 本地归档文件不走缓存副本删除，但统一登记活跃读取，便于后续扩展
    // （例如用户手动删除归档文件时等待读取结束）。用文件路径作键，避免
    // 无 cacheKey 时全部落到同一个 `local:` 键上。
    final readerKey = 'local:${file.path}';
    _enterAudioRead(readerKey);
    try {
      await _serveFile(
        request,
        file,
        contentType: contentType,
        duration: duration,
      );
    } finally {
      _leaveAudioRead(readerKey);
    }
  }

  /// 读正式缓存文件并响应（含命中日志与进度上报）。
  Future<void> _serveCachedFile(
    HttpRequest request,
    RemoteEntry entry,
    File file,
    String? cacheKey,
  ) async {
    // 旧缓存没有时长时，首次命中顺手探测一次并写入索引（只读头 / 尾字节，
    // 不整文件读入；失败回退声明时长，不影响读盘）。
    var duration = _durationForCache(entry, cacheKey);
    if (duration == null || _cacheIndex?.durationOf(entry.cacheId) == null) {
      final probed = await _probeAndRememberDuration(entry.cacheId, file);
      if (probed != null) duration = probed;
    }
    try {
      _cacheIndex?.touch(
        entry.cacheId,
        sizeBytes: await file.length(),
        kind: 'audio',
        durationMs: duration?.inMilliseconds,
      );
    } catch (_) {
      // 索引更新失败不影响读盘。
    }
    _reportProgress(cacheKey, const CacheFileProgress());
    // 先登记活跃读取再触发归档认领：归档成功后要删缓存副本，必须等这次
    // 响应读完，否则刚触发就删会让当前请求读不到文件（尤其 Windows）。
    _enterAudioRead(entry.cacheId);
    try {
      // 命中已存在的完整缓存也触发归档认领：上次归档可能因开关关闭/失败
      // 没完成，用户这次打开了开关就能直接入库，不必重新下载。
      _maybeClaimArchive(cacheKey, entry.cacheId, file, entry.contentType);
      final contentType = await _localContentType(entry);
      AppLogger.instance.info(
        LogModule.proxy,
        '音频命中本地文件',
        fields: {
          'bytes': '${await file.length()}',
          'cacheKey': cacheKey ?? '',
          'contentType': contentType,
        },
      );
      await _serveFile(
        request,
        file,
        contentType: contentType,
        duration: duration,
      );
    } finally {
      _leaveAudioRead(entry.cacheId);
    }
  }

  /// 整段请求：从缓存任务的 `.part` 边下边读给播放器。
  ///
  /// 任务在后台继续下载；播放器断开只是停止本次读取并释放读租约，
  /// 不会取消任务。
  Future<void> _streamTaskToResponse(
    HttpRequest request,
    AudioCacheTask task,
    RemoteEntry entry,
    File file,
    String? cacheKey,
    String contentType,
    int total,
    String? rawRange,
  ) async {
    if (!task.acquireReader()) {
      // 任务已进入收尾：等它彻底结束（rename/删除落定）再决定命中正式缓存
      // 还是回退上游。只等 finalized 会在 `.part` 还没改名时误判为无缓存，
      // 直接走上游透传，与归档完成后才到达的请求行为不一致。
      await task.archiveDone;
      if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
        await _serveCachedFile(request, entry, file, cacheKey);
        return;
      }
      final fallbackUrl = task.url ?? task.fallbackUrl;
      if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
        await _proxyPassthrough(
          request,
          fallbackUrl,
          task.headers ?? task.fallbackHeaders,
          rawRange,
          cacheKey: cacheKey,
        );
      } else {
        respondNotFound(request);
      }
      return;
    }
    RandomAccessFile? raf;
    var released = false;
    try {
      try {
        raf = await task.partFile.open(mode: FileMode.read);
      } catch (_) {
        // 任务已收尾（`.part` 被改名/删除），按正式缓存处理。
        task.releaseReader();
        released = true;
        await _afterTaskReaderFallback(
          request,
          task,
          file,
          entry,
          cacheKey,
          rawRange,
        );
        return;
      }
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      response.statusCode = HttpStatus.ok;
      response.headers.contentLength = total;
      _applyDlnaHeaders(response, duration: _durationForCache(entry, cacheKey));
      if (request.method == 'HEAD') {
        task.releaseReader();
        released = true;
        try {
          await response.close();
        } catch (_) {
          // 客户端已断开，忽略。
        }
        return;
      }
      var clientGone = false;
      final closed = Completer<void>();
      unawaited(
        response.done.then(
          (_) {
            // 我们还没主动 close 时 done 就完成，说明客户端那头已断开。
            clientGone = true;
            if (!closed.isCompleted) closed.complete();
          },
          onError: (Object _) {
            clientGone = true;
            if (!closed.isCompleted) closed.complete();
          },
        ),
      );
      var readPos = 0;
      try {
        while (true) {
          final available = task.downloadedBytes - readPos;
          if (available > 0) {
            final want = available > 64 * 1024 ? 64 * 1024 : available;
            await raf.setPosition(readPos);
            final data = await raf.read(want);
            if (data.isEmpty) break;
            readPos += data.length;
            response.add(data);
            continue;
          }
          if (task.downloadDone) break;
          if (clientGone) break;
          await Future.any<void>([task.nextChange(), closed.future]);
        }
      } catch (_) {
        // 客户端断开 / 响应关闭，停止本次读取；任务继续。
      }
      try {
        await raf.close();
      } catch (_) {
        // 忽略。
      }
      raf = null;
      // 先释放读租约，任务才能完成 rename / 删除。
      task.releaseReader();
      released = true;
      // 等任务真正收尾再关闭响应：保证客户端拿到 EOF 时正式缓存已落盘。
      await task.archiveDone;
      try {
        await response.flush();
        await response.close();
      } catch (_) {
        // 客户端已断开，忽略。
      }
    } finally {
      try {
        await raf?.close();
      } catch (_) {
        // 忽略。
      }
      if (!released) task.releaseReader();
    }
  }

  /// 读租约获取失败或 `.part` 已不存在时的兜底：正式缓存 → 上游透传 → 404。
  Future<void> _afterTaskReaderFallback(
    HttpRequest request,
    AudioCacheTask task,
    File file,
    RemoteEntry entry,
    String? cacheKey,
    String? rawRange,
  ) async {
    await task.archiveDone;
    if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
      await _serveCachedFile(request, entry, file, cacheKey);
      return;
    }
    final fallbackUrl = task.url ?? task.fallbackUrl;
    if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
      await _proxyPassthrough(
        request,
        fallbackUrl,
        task.headers ?? task.fallbackHeaders,
        rawRange,
        cacheKey: cacheKey,
      );
    } else {
      respondNotFound(request);
    }
  }

  /// 从 `.part` 读取已下载的 Range 区间并返回 206。
  ///
  /// 起点已下到就边下边读（缓存进度追上后继续），只有起点在超时内
  /// 还没下到才返回 false，由调用方回退上游透传。
  Future<bool> _servePartRange(
    HttpRequest request,
    AudioCacheTask task,
    File file,
    int start,
    int end,
    int total,
    String contentType,
    String? cacheKey,
    RemoteEntry entry,
    String? rawRange,
  ) async {
    if (!task.acquireReader()) {
      // 同 `_streamTaskToResponse`：等任务彻底收尾，避免 `.part` 未改名时
      // 误判为无缓存而回退上游透传。
      await task.archiveDone;
      if (await hasContent(file, minBytes: MediaProxyServer._minAudioBytes)) {
        await _serveCachedFile(request, entry, file, cacheKey);
        return true;
      }
      return false;
    }
    RandomAccessFile? raf;
    try {
      try {
        raf = await task.partFile.open(mode: FileMode.read);
      } catch (_) {
        return false;
      }
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
      response.headers.contentLength = end - start + 1;
      _applyDlnaHeaders(response, duration: _durationForCache(entry, cacheKey));
      if (request.method == 'HEAD') {
        try {
          await response.close();
        } catch (_) {
          // 客户端已断开，忽略。
        }
        return true;
      }
      var clientGone = false;
      final closed = Completer<void>();
      unawaited(
        response.done.then(
          (_) {
            // 我们还没主动 close 时 done 就完成，说明客户端那头已断开。
            clientGone = true;
            if (!closed.isCompleted) closed.complete();
          },
          onError: (Object _) {
            clientGone = true;
            if (!closed.isCompleted) closed.complete();
          },
        ),
      );
      var pos = start;
      try {
        while (pos <= end) {
          final available = task.downloadedBytes - pos;
          if (available > 0) {
            final remaining = end + 1 - pos;
            final want = available < remaining
                ? (available > 64 * 1024 ? 64 * 1024 : available)
                : (remaining > 64 * 1024 ? 64 * 1024 : remaining);
            await raf.setPosition(pos);
            final data = await raf.read(want);
            if (data.isEmpty) break;
            pos += data.length;
            response.add(data);
            continue;
          }
          if (task.downloadDone) break;
          if (clientGone) break;
          try {
            await Future.any<void>([task.nextChange(), closed.future])
                .timeout(MediaProxyServer._readTimeout);
          } on TimeoutException {
            break;
          }
        }
      } catch (_) {
        // 客户端断开，忽略。
      }
      try {
        await response.flush();
        await response.close();
      } catch (_) {
        // 客户端已断开，忽略。
      }
      return true;
    } finally {
      try {
        await raf?.close();
      } catch (_) {
        // 忽略。
      }
      task.releaseReader();
    }
  }

  /// 直接透传上游响应（不写盘）：用于不可缓存响应与 Range 等待超时回退。
  Future<void> _proxyPassthrough(
    HttpRequest request,
    String url,
    Map<String, String>? headers,
    String? rawRange, {
    String? cacheKey,
  }) async {
    final client = _newHttpClient();
    try {
      final upstreamRequest = await client
          .openUrl(request.method, Uri.parse(url))
          .timeout(MediaProxyServer._readTimeout);
      applyHeaders(upstreamRequest, headers);
      final raw = rawRange?.trim();
      if (raw != null && raw.isNotEmpty && raw != 'bytes=0-') {
        upstreamRequest.headers.set(HttpHeaders.rangeHeader, raw);
      }
      final upstream = await upstreamRequest.close().timeout(
        MediaProxyServer._readTimeout,
      );
      if (MediaProxyServer._isLinkExpired(upstream.statusCode)) {
        await upstream.drain<void>().catchError((_) {});
        respondNotFound(request);
        return;
      }
      _markResolveSucceeded(cacheKey);
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        upstream.headers.contentType?.toString() ?? guessAudioType(url),
      );
      _applyDlnaHeaders(response, duration: _durationForKey(cacheKey));
      response.statusCode = upstream.statusCode;
      final contentRange = upstream.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      if (contentRange != null) {
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      if (upstream.contentLength >= 0) {
        response.headers.contentLength = upstream.contentLength;
      }
      var clientGone = false;
      unawaited(
        response.done.catchError((Object _) {
          clientGone = true;
        }),
      );
      try {
        await for (final chunk in upstream.timeout(
          MediaProxyServer._readTimeout,
        )) {
          if (clientGone) break;
          response.add(chunk);
        }
      } catch (_) {
        // 上游中断或客户端断开。
      }
      try {
        await response.close();
      } catch (_) {
        // 客户端已断开，忽略。
      }
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '代理透传失败',
        fields: {'host': hostOf(url), 'kind': describeError(e)},
        exception: e,
      );
      try {
        await request.response.close();
      } catch (_) {
        // 忽略。
      }
      respondNotFound(request);
    } finally {
      client.close(force: true);
    }
  }

  /// 从磁盘文件响应，支持 Range 断点与 HEAD 探测。
  ///
  /// [duration] 是音频容器时长；封面等非音频资源不传，不写时长头。
  Future<void> _serveFile(
    HttpRequest request,
    File file, {
    required String contentType,
    Duration? duration,
  }) async {
    final total = await file.length();
    final range = parseRange(
      request.headers.value(HttpHeaders.rangeHeader),
      total,
    );
    final response = request.response;
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=86400',
    );
    _applyDlnaHeaders(response, duration: duration);
    // 每个响应后立即断开连接：播放器会并发大量 Range 请求，
    // keep-alive 连接在 iOS 上会累积到耗尽文件句柄。
    response.headers.set(HttpHeaders.connectionHeader, 'close');
    if (range == null) {
      response.statusCode = HttpStatus.ok;
      response.headers.contentLength = total;
      if (request.method != 'HEAD') {
        await response.addStream(file.openRead());
      }
    } else {
      final (start, end) = range;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
      response.headers.contentLength = end - start + 1;
      if (request.method != 'HEAD') {
        await response.addStream(file.openRead(start, end + 1));
      }
    }
    // 先把数据真正写进 socket 再 close：大文件走本地缓存时，客户端可能
    // 还没读完内核缓冲就遇到 close，表现为 `Connection closed while
    // receiving data`。flush 后 close 能避免这类截断。
    await response.flush();
    await response.close();
  }
}
