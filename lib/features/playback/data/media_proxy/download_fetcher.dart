part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member

/// 一次显式下载的拉取结果。
class DownloadFetchResult {
  const DownloadFetchResult({
    required this.file,
    required this.contentType,
    required this.bytes,
  });

  /// 下载完成的临时文件（调用方负责归档后清理）。
  final File file;

  /// 上游声明的 MIME（可能为空）。
  final String? contentType;

  /// 实际收到的总字节数。
  final int bytes;
}

/// 显式下载失败：带可读原因与是否值得自动重试。
class DownloadFetchException implements Exception {
  const DownloadFetchException(this.message, {this.retryable = true});

  final String message;
  final bool retryable;

  @override
  String toString() => message;
}

/// 下载被主动取消（暂停/取消）：`.part` 文件保留，供下次续传。
class DownloadFetchCancelled implements Exception {
  const DownloadFetchCancelled();

  @override
  String toString() => '下载已取消';
}

extension DownloadFetcherExt on MediaProxyServer {
  /// 把一首曲目下载到 [partFile]，支持从已有字节续传。
  ///
  /// 复用代理自身的取链与网络设施，不另起一套 HTTP 客户端：
  /// 1. 链接缓存命中则复用，否则经注入的 [trackResolver] 取链（含兜底）；
  /// 2. 链接过期（401/403/404/410）时淘汰缓存重新取链一次；
  /// 3. `.part` 已有字节时用 Range 续传，上游不支持 Range 则从头重下；
  /// 4. 每收一段回调一次进度；[isCancelled] 为真时立即停手并保留 `.part`。
  Future<DownloadFetchResult> downloadAudioToFile({
    required String cacheKey,
    required Track item,
    required String quality,
    required File partFile,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  }) async {
    var resumeFrom = 0;
    try {
      if (await partFile.exists()) resumeFrom = await partFile.length();
    } catch (_) {
      resumeFrom = 0;
    }

    final client = _newHttpClient();
    RandomAccessFile? raf;
    try {
      // ---- 取链：链接缓存 → 解析器（含兜底） ----
      String? url;
      Map<String, String>? headers;
      final cached = _linkStore?.get(cacheKey);
      if (cached != null && cached.url.isNotEmpty) {
        url = cached.url;
        headers = cached.headers;
      }
      if (url == null || url.isEmpty) {
        final resolved = await _resolveRemote(
          cacheKey,
          track: TrackRef(item: item, quality: quality),
        );
        if (resolved == null) {
          throw const DownloadFetchException('无法获取下载链接');
        }
        url = resolved.url;
        headers = resolved.headers;
      }
      if (isCancelled()) throw const DownloadFetchCancelled();

      // ---- 发起请求（Range 续传 / 链接过期重取 / 416 重下） ----
      HttpClientResponse? upstream;
      var startOffset = 0;
      var totalLength = -1;
      var restarted = false;
      for (var attempt = 0; attempt < 4; attempt++) {
        if (isCancelled()) throw const DownloadFetchCancelled();
        final requestOffset = resumeFrom;
        final request = await client
            .getUrl(Uri.parse(url!))
            .timeout(MediaProxyServer._readTimeout);
        applyHeaders(request, headers);
        if (requestOffset > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$requestOffset-');
        }
        final response = await request.close().timeout(
          MediaProxyServer._readTimeout,
        );

        if (MediaProxyServer._isLinkExpired(response.statusCode)) {
          await response.drain<void>().catchError((_) {});
          if (attempt == 0) {
            _linkStore?.remove(cacheKey);
            final retried = await _resolveRemote(
              cacheKey,
              track: TrackRef(item: item, quality: quality),
            );
            if (retried != null) {
              url = retried.url;
              headers = retried.headers;
              continue;
            }
          }
          throw const DownloadFetchException('下载链接已过期');
        }

        if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
          await response.drain<void>().catchError((_) {});
          // 残片已失效（或服务端不支持该区间）：清掉重下。
          if (requestOffset > 0 && !restarted) {
            resumeFrom = 0;
            restarted = true;
            try {
              if (await partFile.exists()) await partFile.delete();
            } catch (_) {
              // 忽略。
            }
            continue;
          }
          throw const DownloadFetchException('下载地址不支持断点续传', retryable: false);
        }

        final ok =
            response.statusCode == HttpStatus.ok ||
            response.statusCode == HttpStatus.partialContent;
        if (!ok) {
          await response.drain<void>().catchError((_) {});
          throw DownloadFetchException('上游响应异常（HTTP ${response.statusCode}）');
        }

        final mime = response.headers.contentType?.mimeType ?? '';
        if (!looksLikeAudio(mime)) {
          await response.drain<void>().catchError((_) {});
          throw DownloadFetchException('上游返回的不是音频（$mime）', retryable: false);
        }

        if (response.statusCode == HttpStatus.ok) {
          // 上游忽略 Range（或本来就没请求区间）：从头写，丢弃旧残片。
          startOffset = 0;
          totalLength = response.contentLength;
        } else {
          final contentRange = response.headers.value(
            HttpHeaders.contentRangeHeader,
          );
          if (requestOffset > 0 &&
              !MediaProxyServer.isAcceptableResumeResponse(
                statusCode: response.statusCode,
                contentRange: contentRange,
                expectedStart: requestOffset,
              )) {
            await response.drain<void>().catchError((_) {});
            if (!restarted) {
              resumeFrom = 0;
              restarted = true;
              try {
                if (await partFile.exists()) await partFile.delete();
              } catch (_) {
                // 忽略。
              }
              continue;
            }
            throw const DownloadFetchException('续传响应异常');
          }
          startOffset = requestOffset;
          final totalText = contentRange?.split('/').last.trim();
          final parsedTotal = totalText == null
              ? null
              : int.tryParse(totalText);
          if (parsedTotal != null && parsedTotal > 0) {
            totalLength = parsedTotal;
          } else if (response.contentLength >= 0) {
            totalLength = startOffset + response.contentLength;
          } else {
            totalLength = -1;
          }
        }
        upstream = response;
        break;
      }
      if (upstream == null) throw const DownloadFetchException('下载失败');

      // ---- 落盘 ----
      await partFile.parent.create(recursive: true);
      raf = await partFile.open(
        mode: startOffset == 0 ? FileMode.write : FileMode.append,
      );
      var received = startOffset;
      final expected = totalLength >= 0 ? totalLength : null;
      onProgress(received, expected);
      try {
        await for (final chunk in upstream.timeout(
          MediaProxyServer._readTimeout,
        )) {
          if (isCancelled()) throw const DownloadFetchCancelled();
          await raf.writeFrom(chunk);
          received += chunk.length;
          onProgress(received, expected);
        }
      } catch (e) {
        if (e is DownloadFetchCancelled) rethrow;
        // 断流：保留已落盘字节，交给上层退避重试（下次 Range 续传）。
        throw DownloadFetchException('下载中断：${describeError(e)}');
      }
      await raf.flush();
      await raf.close();
      raf = null;
      if (isCancelled()) throw const DownloadFetchCancelled();

      if (expected != null && received < expected) {
        throw DownloadFetchException('下载未完成（$received/$expected）');
      }
      if (received < MediaProxyServer._minAudioBytes) {
        await _deleteDownloadFileQuietly(partFile);
        throw const DownloadFetchException('下载内容不是有效音频', retryable: false);
      }
      if (MediaProxyServer.looksLikeShortTrial(
        received: received,
        duration: item.duration,
        expectedLength: expected,
      )) {
        await _deleteDownloadFileQuietly(partFile);
        throw const DownloadFetchException('疑似试听片段，已放弃下载', retryable: false);
      }
      return DownloadFetchResult(
        file: partFile,
        contentType: upstream.headers.contentType?.toString(),
        bytes: received,
      );
    } finally {
      try {
        await raf?.close();
      } catch (_) {
        // 忽略。
      }
      client.close(force: true);
    }
  }

  Future<void> _deleteDownloadFileQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (e) {
      // 删不掉（典型是 Windows 上句柄未关）要留痕，否则残片会默默占着磁盘。
      AppLogger.instance.warn(
        LogModule.storage,
        '删除下载临时文件失败',
        fields: {'path': file.path, 'kind': describeError(e)},
        exception: e,
      );
    }
  }
}
