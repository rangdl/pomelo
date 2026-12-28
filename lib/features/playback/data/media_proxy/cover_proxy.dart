part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension CoverProxyExt on MediaProxyServer {
  Future<void> _acquireCoverSlot() async {
    if (_coverInFlight < MediaProxyServer._maxCoverConcurrency) {
      _coverInFlight++;
      return;
    }
    final waiter = Completer<void>();
    _coverWaiters.add(waiter);
    try {
      // 后台冻结或上游半死连接可能让前面的请求长期不释放槽位；
      // 这里加超时，超时后直接放弃本次封面请求，避免整页封面永久排队。
      await waiter.future.timeout(MediaProxyServer._coverSlotTimeout);
    } on TimeoutException {
      // 若等待者已被 _releaseCoverSlot 移出并把名额交给本次请求，超时放弃时
      // 必须把名额还回去，否则并发名额会永久少一个。
      if (!_coverWaiters.remove(waiter)) _releaseCoverSlot();
      rethrow;
    }
  }

  void _releaseCoverSlot() {
    if (_coverWaiters.isNotEmpty) {
      // 直接把名额交给下一个等待者，避免「先减再加」被插队。
      final waiter = _coverWaiters.removeAt(0);
      if (!waiter.isCompleted) waiter.complete();
      return;
    }
    if (_coverInFlight > 0) _coverInFlight--;
  }

  /// 预取封面到磁盘（失败静默）。
  ///
  /// 只处理 http(s)：插件可能返回 `data:` 内联图片或本地路径，无法预取。
  Future<void> prefetchCover(String remoteUrl) async {
    if (!isRemoteHttpUrl(remoteUrl)) return;
    final token = _hash('cover:$remoteUrl');
    // 明确重新预取时清掉瞬时失败负缓存（网络抖动/槽位超时），
    // 长期失败（证书、返回非图片）仍保留，遵守 pitfalls §4 的负缓存要求。
    if (_coverTransientFailures.remove(token) != null) {
      _coverFailures.remove(token);
    }
    final file = coverFile(_root, token);
    if (await hasContent(file)) return;
    // 与 _serveCover 共用并发池：预取和列表请求会同时打向同一批 CDN。
    try {
      await _acquireCoverSlot();
    } on TimeoutException {
      AppLogger.instance.debug(
        LogModule.proxy,
        '预取封面失败',
        fields: {'host': hostOf(remoteUrl), 'kind': '并发槽等待超时'},
      );
      return;
    }
    final client = _newHttpClient(timeoutSeconds: 10);
    try {
      final request = await client
          .getUrl(Uri.parse(remoteUrl))
          .timeout(MediaProxyServer._readTimeout);
      applyHeaders(request, null);
      // 建连超时不够：半死的 CDN 连接会让读取永久挂起，这里对关闭与读字节
      // 各加读超时，超时即断开，避免预取协程与句柄长期占用。
      final response = await request.close().timeout(
        MediaProxyServer._readTimeout,
      );
      if (response.statusCode != HttpStatus.ok) return;
      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(MediaProxyServer._readTimeout);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.proxy,
        '预取封面失败',
        fields: {'host': hostOf(remoteUrl), 'kind': describeError(e)},
      );
    } finally {
      client.close(force: true);
      _releaseCoverSlot();
    }
  }

  Future<void> _serveCover(HttpRequest request, RemoteEntry entry) async {
    final file = coverFile(_root, entry.cacheId);
    if (await hasContent(file, minBytes: MediaProxyServer._minCoverBytes)) {
      try {
        _cacheIndex?.touch(
          entry.cacheId,
          sizeBytes: await file.length(),
          kind: 'cover',
        );
      } catch (_) {
        // 索引更新失败不影响读盘。
      }
      await _serveFile(request, file, contentType: guessImageType(entry.url));
      return;
    }

    // 负缓存：刚失败的地址短时间内不再重试。
    //
    // 列表/播放页会对同一张封面反复发请求，证书不匹配这类失败在短时间内
    // 不可能自愈；不拦住的话日志会被同一条错误刷屏，真正的问题反而被淹没。
    final failedAt = _coverFailures[entry.cacheId];
    if (failedAt != null) {
      // 瞬时失败只冷却 [coverTransientTtl]；其余（内容不可用 / 证书）
      // 冷却 [coverFailureTtl]。两者都可能存在，取较宽松的判定。
      final transientAt = _coverTransientFailures[entry.cacheId];
      final transientExpired =
          transientAt == null ||
          DateTime.now().difference(transientAt) >=
              MediaProxyServer._coverTransientTtl;
      final hardExpired =
          DateTime.now().difference(failedAt) >=
          MediaProxyServer._coverFailureTtl;
      // 没有瞬时标记时，必须等长 TTL 结束才重试。
      final blocked = transientAt == null ? !hardExpired : !transientExpired;
      if (blocked) {
        respondNotFound(request);
        return;
      }
    }

    final client = _newHttpClient();
    try {
      await _acquireCoverSlot();
    } catch (_) {
      // 等不到并发槽位：按瞬时失败处理并返回 404，让 Image 的后续重试
      // 在槽位释放后自然恢复，而不是把请求永久挂起。
      _coverFailures[entry.cacheId] = DateTime.now();
      _coverTransientFailures[entry.cacheId] = DateTime.now();
      AppLogger.instance.warn(
        LogModule.proxy,
        '封面下载异常',
        fields: {
          'host': _hostOf(entry.url),
          'kind': '并发槽等待超时',
          'url': _short(entry.url),
        },
      );
      respondNotFound(request);
      client.close(force: true);
      return;
    }
    try {
      final upstreamRequest = await client
          .getUrl(Uri.parse(entry.url))
          .timeout(MediaProxyServer._readTimeout);
      applyHeaders(upstreamRequest, entry.headers);
      // 与 prefetchCover 保持一致：半死 CDN 连接会让 close() 永久挂起，
      // 占住并发槽和请求连接，必须加读超时。
      final upstream = await upstreamRequest.close().timeout(
        MediaProxyServer._readTimeout,
      );
      if (upstream.statusCode != HttpStatus.ok) {
        _coverFailures[entry.cacheId] = DateTime.now();
        // 带上「哪个地址、哪个主机、什么状态」——没有这些信息，用户报
        // 「封面加载失败」时根本无从复现，只能翻几百行同样的报错。
        AppLogger.instance.warn(
          LogModule.proxy,
          '封面下载失败',
          fields: {
            'status': '${upstream.statusCode}',
            'host': _hostOf(entry.url),
            'url': _short(entry.url),
          },
        );
        respondNotFound(request);
        return;
      }
      // 逐块读取以便对「长时间没有数据」做超时判断。
      final bytes = await upstream
          .timeout(MediaProxyServer._readTimeout)
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
      final contentType = upstream.headers.contentType?.mimeType ?? '';
      // 只缓存「看着像图片且不太小」的响应，防止把错误页写成封面。
      if (bytes.length >= MediaProxyServer._minCoverBytes &&
          contentType.startsWith('image/')) {
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes, flush: true);
        // 成功即清掉失败标记，避免后续请求仍被负缓存挡住。
        _coverFailures.remove(entry.cacheId);
        _coverTransientFailures.remove(entry.cacheId);
        try {
          _cacheIndex?.touch(
            entry.cacheId,
            sizeBytes: bytes.length,
            kind: 'cover',
          );
        } catch (_) {
          // 索引更新失败不影响响应。
        }
        unawaited(enforceLimit());
      } else {
        // 拿到了 200 却不是图片：多半是防盗链返回的 HTML 或空响应。
        // 这类情况同样记入负缓存，并在日志里给出判断依据。
        _coverFailures[entry.cacheId] = DateTime.now();
        AppLogger.instance.warn(
          LogModule.proxy,
          '封面内容不可用（返回的不是图片）',
          fields: {
            'host': _hostOf(entry.url),
            'bytes': '${bytes.length}',
            'contentType': contentType.isEmpty ? '未知' : contentType,
            'url': _short(entry.url),
          },
        );
      }

      final response = request.response;
      response.statusCode = HttpStatus.ok;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        upstream.headers.contentType?.toString() ?? guessImageType(entry.url),
      );
      if (bytes.length >= MediaProxyServer._minCoverBytes) {
        response.headers.set(
          HttpHeaders.cacheControlHeader,
          'public, max-age=86400',
        );
      }
      response.headers.contentLength = bytes.length;
      response.add(bytes);
      await response.close();
    } catch (e) {
      // 连接类失败（DNS/建连/超时）多半是瞬时网络抖动，冷却时间要比
      // 「内容不可用」短得多：按 10 分钟算的话弱网下一次抖动就让封面
      // 整片空白。证书与防盗链这类才值得长时间不重试。
      final transient = _isTransientCoverError(e);
      _coverFailures[entry.cacheId] = DateTime.now();
      if (transient) {
        _coverTransientFailures[entry.cacheId] = DateTime.now();
      }
      // 分开描述错误类型：证书问题要去换 https 源或放行该 CDN，
      // 超时/解析失败则是另一回事，混在一句 "$e" 里没法区分。
      AppLogger.instance.warn(
        LogModule.proxy,
        '封面下载异常',
        fields: {
          'host': _hostOf(entry.url),
          'kind': _describeError(e),
          'url': _short(entry.url),
        },
        exception: e,
      );
      respondNotFound(request);
    } finally {
      client.close(force: true);
      _releaseCoverSlot();
    }
  }

  /// 是否是「过一会儿可能自己好」的错误。
  static bool _isTransientCoverError(Object error) {
    if (error is SocketException || error is TimeoutException) return true;
    final text = error.toString();
    // TLS 证书问题不会自愈，不放行就一直是同样结果。
    if (text.contains('CERTIFICATE_VERIFY_FAILED') ||
        text.contains('HandshakeException')) {
      return false;
    }
    return text.contains('Connection') || text.contains('timed out');
  }
}
