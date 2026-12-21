part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension FileSourceProxyExt on MediaProxyServer {
  /// 读文件源（local / webdav / sftp / smb / nfs）并响应（支持 Range）。
  Future<void> _serveFileSource(
    HttpRequest request,
    RemoteEntry entry,
    String? cacheKey,
  ) async {
    final reader = fileSourceReader;
    final statReader = fileSourceStat;
    final fileSourceId = entry.fileSourceId;
    final path = entry.filePath;
    if (reader == null || fileSourceId == null || path == null) {
      AppLogger.instance.warn(
        LogModule.proxy,
        '文件源读取器未注入，返回 404',
        fields: {
          'cacheKey': cacheKey ?? '',
          'fileSourceId': '${fileSourceId ?? ''}',
          'path': path ?? '',
        },
      );
      respondNotFound(request);
      return;
    }
    final rawRange = request.headers.value(HttpHeaders.rangeHeader)?.trim();
    // 优先用 stat 拿总长度，只发一次带 Range 的读取；未注入 stat 时退回
    // 用整文件流探测总长度（兼容旧调用方）。
    FileRangeStream? probe;
    int total;
    String? knownContentType;
    if (statReader != null) {
      try {
        final meta = await statReader(fileSourceId, path);
        if (meta == null || meta.isDirectory) {
          respondNotFound(request);
          return;
        }
        total = meta.size;
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '文件源 stat 失败，返回 404',
          fields: {
            'cacheKey': cacheKey ?? '',
            'path': path,
            'kind': describeError(e),
          },
          exception: e,
        );
        respondNotFound(request);
        return;
      }
    } else {
      try {
        probe = await reader(fileSourceId, path);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '文件源打开失败，返回 404',
          fields: {
            'cacheKey': cacheKey ?? '',
            'path': path,
            'kind': describeError(e),
          },
          exception: e,
        );
        respondNotFound(request);
        return;
      }
      if (probe == null) {
        respondNotFound(request);
        return;
      }
      total = probe.totalLength;
      knownContentType = probe.contentType;
    }
    final range = parseRange(rawRange, total);
    // 先把实际要发送的流准备好，确认存在后再写响应头——否则 404 会落在
    // 已经设成 206 的响应上。
    FileRangeStream? part;
    if (range != null) {
      final (start, end) = range;
      // 关掉探测用的整文件流，避免远端整文件下载。
      if (probe != null) {
        unawaited(probe.stream.listen(null).cancel());
        probe = null;
      }
      try {
        part = await reader(fileSourceId, path, range: ByteRange(start, end));
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '文件源区间读取失败，返回 404',
          fields: {
            'cacheKey': cacheKey ?? '',
            'path': path,
            'kind': describeError(e),
          },
          exception: e,
        );
        respondNotFound(request);
        return;
      }
      if (part == null) {
        respondNotFound(request);
        return;
      }
    } else if (probe == null) {
      try {
        probe = await reader(fileSourceId, path);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '文件源打开失败，返回 404',
          fields: {
            'cacheKey': cacheKey ?? '',
            'path': path,
            'kind': describeError(e),
          },
          exception: e,
        );
        respondNotFound(request);
        return;
      }
      if (probe == null) {
        respondNotFound(request);
        return;
      }
      knownContentType = probe.contentType;
    }
    final response = request.response;
    final contentType =
        part?.contentType ??
        probe?.contentType ??
        knownContentType ??
        entry.contentType ??
        guessAudioType(path);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);
    response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=86400',
    );
    response.headers.set(HttpHeaders.connectionHeader, 'close');
    _applyDlnaHeaders(response, duration: _durationForCache(entry, cacheKey));
    _reportProgress(cacheKey, const CacheFileProgress());
    try {
      if (range == null) {
        response.statusCode = HttpStatus.ok;
        response.headers.contentLength = total;
        await response.addStream(probe!.stream);
      } else {
        final (start, end) = range;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
        response.headers.contentLength = end - start + 1;
        await response.addStream(part!.stream);
      }
      await response.flush();
      await response.close();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.proxy,
        '文件源转发失败',
        fields: {'path': path, 'kind': describeError(e)},
        exception: e,
      );
      try {
        await response.close();
      } catch (_) {
        // 忽略。
      }
    }
  }
}
