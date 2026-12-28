part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension AudioDownloaderExt on MediaProxyServer {
  /// 确保某个 cacheId 有独立缓存任务在跑（单飞）。
  AudioCacheTask _ensureCacheTask(
    String cacheId,
    String? cacheKey,
    RemoteEntry entry,
  ) {
    final existing = _cacheTasks[cacheId];
    if (existing != null && !existing.isFinalized) return existing;
    final audioFile = _audioFile(cacheId);
    final task = AudioCacheTask(
      cacheId: cacheId,
      cacheKey: cacheKey,
      entry: entry,
      partFile: File('${audioFile.path}.part'),
      audioFile: audioFile,
    );
    _cacheTasks[cacheId] = task;
    unawaited(_runCacheTask(task));
    return task;
  }

  /// 取任务要用的上游地址：链接缓存 → 取链（含兜底）。
  Future<ProxiedSource?> _taskSource(AudioCacheTask task) async {
    var url = task.entry.url;
    var headers = task.entry.headers;
    final cacheKey = task.cacheKey;
    if (cacheKey != null) {
      final cached = _linkStore?.get(cacheKey);
      if (cached != null) {
        url = cached.url;
        headers = cached.headers;
        _reportProgress(cacheKey, const CacheLinkProgress());
      }
      if (url.isEmpty) {
        AppLogger.instance.info(
          LogModule.proxy,
          '无链接缓存，开始取链',
          fields: {'cacheKey': cacheKey},
        );
        final resolveWatch = Stopwatch()..start();
        final resolved = await _resolveRemote(
          cacheKey,
          track: task.entry.track,
        );
        AppLogger.instance.info(
          LogModule.proxy,
          resolved == null ? '取链失败' : '取链完成',
          fields: {
            'cacheKey': cacheKey,
            'elapsedMs': '${resolveWatch.elapsedMilliseconds}',
            if (resolved != null) 'host': hostOf(resolved.url),
          },
        );
        if (resolved == null) {
          task.resolveError = _lastResolveErrors.remove(cacheKey);
          final auto =
              task.entry.track?.auto ?? _tracks[cacheKey]?.auto ?? false;
          _reportProgress(
            cacheKey,
            ResolveFailedProgress(error: task.resolveError, auto: auto),
          );
          return null;
        }
        url = resolved.url;
        headers = resolved.headers;
      }
    }
    if (url.isEmpty) return null;
    return ProxiedSource(url, headers, true);
  }

  /// 独立缓存任务主体：取链 → 无 Range 拉上游 → 顺序写 `.part` →
  /// 断流 Range 续传 → 校验后原子改名 `.audio`。
  ///
  /// 任务不依附于播放器的 HTTP 连接：播放器断开、切歌都不取消它。
  Future<void> _runCacheTask(AudioCacheTask task) async {
    final client = _newHttpClient();
    task.client = client;
    RandomAccessFile? raf;
    var received = 0;
    try {
      final source = await _taskSource(task);
      if (source == null) {
        task.resolveFailed = true;
        return;
      }
      if (task.cancelled) return;
      var url = source.url;
      var headers = source.headers;

      HttpClientResponse? upstream;
      for (var attempt = 0; attempt < 2; attempt++) {
        if (task.cancelled) return;
        final upstreamRequest = await client
            .getUrl(Uri.parse(url))
            .timeout(MediaProxyServer._readTimeout);
        applyHeaders(upstreamRequest, headers);
        final upstreamWatch = Stopwatch()..start();
        final candidate = await upstreamRequest.close().timeout(
          MediaProxyServer._readTimeout,
        );
        AppLogger.instance.info(
          LogModule.proxy,
          '上游已响应',
          fields: {
            'status': '${candidate.statusCode}',
            'host': hostOf(url),
            'contentLength': '${candidate.contentLength}',
            'mime': candidate.headers.contentType?.mimeType ?? '',
            'upstreamMs': '${upstreamWatch.elapsedMilliseconds}',
          },
        );
        if (MediaProxyServer._isLinkExpired(candidate.statusCode)) {
          await candidate.drain<void>().catchError((_) {});
          AppLogger.instance.warn(
            LogModule.proxy,
            '播放链接已过期，准备重新取链',
            fields: {'status': '${candidate.statusCode}'},
          );
          onLinkExpired?.call(task.cacheKey, task.cacheId);
          if (task.cacheKey != null) {
            onResolveProgress?.call(
              task.cacheKey!,
              const LinkExpiredProgress(),
            );
            _linkStore?.remove(task.cacheKey!);
            if (attempt == 0) {
              final retried = await _resolveRemote(
                task.cacheKey,
                track: task.entry.track,
              );
              if (retried != null) {
                url = retried.url;
                headers = retried.headers;
                continue;
              }
            }
          }
          task.linkExpired = true;
          return;
        }
        upstream = candidate;
        break;
      }
      if (upstream == null) {
        task.linkExpired = true;
        return;
      }
      if (task.cancelled) {
        await upstream.drain<void>().catchError((_) {});
        return;
      }

      final length = upstream.contentLength;
      final mime = upstream.headers.contentType?.mimeType ?? '';
      final cacheable =
          upstream.statusCode == HttpStatus.ok &&
          length >= MediaProxyServer._minAudioBytes &&
          looksLikeAudio(mime);
      if (!cacheable) {
        await upstream.drain<void>().catchError((_) {});
        task.fallbackUrl = url;
        task.fallbackHeaders = headers;
        // 上游有响应、只是不可缓存：透传也算取链成功（拿到链接 + 数据流）。
        _markResolveSucceeded(task.cacheKey, track: task.entry.track);
        AppLogger.instance.info(
          LogModule.proxy,
          '上游响应不可缓存，回退直通',
          fields: {
            'cacheKey': task.cacheKey ?? '',
            'status': '${upstream.statusCode}',
            'contentLength': '$length',
            'mime': mime,
          },
        );
        return;
      }

      await task.partFile.parent.create(recursive: true);
      // 从头写：旧残片一律覆盖丢弃，不跨请求拼接。
      raf = await task.partFile.open(mode: FileMode.write);
      task.url = url;
      task.headers = headers;
      task.totalLength = length;
      task.contentType =
          upstream.headers.contentType?.toString() ?? guessAudioType(url);
      task.headersReady = true;
      // 上游返回了可读音频流并已落到 `.part`：取链成功，连续失败计数清零。
      _markResolveSucceeded(task.cacheKey, track: task.entry.track);
      task.notify();

      var resumeAttempts = 0;
      var current = upstream;
      while (true) {
        try {
          await for (final chunk in current.timeout(
            MediaProxyServer._readTimeout,
          )) {
            if (task.cancelled) break;
            await raf.writeFrom(chunk);
            received += chunk.length;
            task.downloadedBytes = received;
            task.notify();
          }
        } catch (e) {
          AppLogger.instance.debug(
            LogModule.proxy,
            '上游音频流中断',
            fields: {
              'cacheKey': task.cacheKey ?? '',
              'received': '$received',
              'expected': '$length',
              'kind': describeError(e),
            },
          );
        }
        if (task.cancelled) break;
        if (received >= length) break;
        if (resumeAttempts >= MediaProxyServer._maxResumeRetries) break;

        HttpClientResponse? next;
        var fatal = false;
        while (resumeAttempts < MediaProxyServer._maxResumeRetries) {
          resumeAttempts++;
          await Future<void>.delayed(
            MediaProxyServer._resumeBackoff * resumeAttempts,
          );
          if (task.cancelled) break;
          try {
            final resumeRequest = await client
                .getUrl(Uri.parse(url))
                .timeout(MediaProxyServer._readTimeout);
            applyHeaders(resumeRequest, headers);
            resumeRequest.headers.set(
              HttpHeaders.rangeHeader,
              'bytes=$received-',
            );
            final candidate = await resumeRequest.close().timeout(
              MediaProxyServer._readTimeout,
            );
            if (!MediaProxyServer.isAcceptableResumeResponse(
              statusCode: candidate.statusCode,
              contentRange: candidate.headers.value(
                HttpHeaders.contentRangeHeader,
              ),
              expectedStart: received,
            )) {
              await candidate.drain<void>().catchError((_) {});
              AppLogger.instance.warn(
                LogModule.proxy,
                '续传响应不可用，放弃续传',
                fields: {
                  'cacheKey': task.cacheKey ?? '',
                  'status': '${candidate.statusCode}',
                  'range':
                      candidate.headers.value(HttpHeaders.contentRangeHeader) ??
                      '',
                  'expectedStart': '$received',
                },
              );
              fatal = true;
              break;
            }
            next = candidate;
            break;
          } catch (e) {
            AppLogger.instance.warn(
              LogModule.proxy,
              '续传连接失败',
              fields: {
                'cacheKey': task.cacheKey ?? '',
                'attempt': '$resumeAttempts',
                'kind': describeError(e),
              },
            );
          }
        }
        if (fatal || next == null) break;
        current = next;
        AppLogger.instance.info(
          LogModule.proxy,
          '弱网断流，已续传',
          fields: {
            'cacheKey': task.cacheKey ?? '',
            'resumeFrom': '$received',
            'attempt': '$resumeAttempts',
            'expected': '$length',
          },
        );
      }

      try {
        await raf.flush();
        await raf.close();
      } catch (_) {
        // 忽略关闭异常，下面统一兜底。
      }
      raf = null;

      // 下载循环结束：先唤醒等待者读完已落盘的数据，再归档/清理。
      task.downloadDone = true;
      task.notify();
      final finished = MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: length,
        received: received,
      );
      final duration =
          task.entry.track?.item.duration ??
          (task.cacheKey == null
              ? null
              : _tracks[task.cacheKey!]?.item.duration);
      final suspectedTrial =
          finished &&
          MediaProxyServer.looksLikeShortTrial(
            received: received,
            duration: duration,
            expectedLength: length,
          );
      task.beginFinalize();
      await task.waitReadersDrained();
      if (!task.cancelled && finished && !suspectedTrial) {
        try {
          await task.partFile.rename(task.audioFile.path);
          task.entry.contentType = upstream.headers.contentType?.toString();
          task.succeeded = true;
          try {
            // 归档成功时解析容器时长并随索引写入；解析失败不影响归档与播放。
            Duration? probed;
            try {
              probed = await probeAudioDuration(task.audioFile);
            } catch (_) {
              probed = null;
            }
            if (probed != null && probed > Duration.zero) {
              _probedDurations[task.cacheId] = probed;
            }
            _cacheIndex?.touch(
              task.cacheId,
              sizeBytes: await task.audioFile.length(),
              kind: 'audio',
              durationMs: probed?.inMilliseconds,
            );
          } catch (_) {
            // 索引更新失败不影响播放。
          }
          unawaited(enforceLimit());
          // 「边听边存」：完整缓存刚归档，通知上层认领（写标签 → 移入本地
          // 音乐库 → 入库 → 延迟删除缓存）。认领是同步登记、异步执行的，
          // 不会拖慢任务收尾，也不会影响现有播放。
          _maybeClaimArchive(
            task.cacheKey,
            task.cacheId,
            task.audioFile,
            upstream.headers.contentType?.toString(),
          );
        } catch (e) {
          AppLogger.instance.warn(
            LogModule.storage,
            '归档音频缓存失败',
            fields: {'kind': describeError(e)},
            exception: e,
          );
        }
      } else if (!task.cancelled) {
        AppLogger.instance.debug(
          LogModule.proxy,
          suspectedTrial ? '疑似试听片段，不写入持久缓存' : '下载未完成，丢弃临时缓存',
          fields: {
            'cacheKey': task.cacheKey ?? '',
            'received': '$received',
            'expected': '$length',
            'suspectedTrial': '$suspectedTrial',
          },
        );
      }
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '缓存任务失败',
        fields: {'cacheKey': task.cacheKey ?? '', 'kind': describeError(e)},
        exception: e,
      );
    } finally {
      try {
        await raf?.close();
      } catch (_) {
        // 忽略。
      }
      client.close(force: true);
      task.client = null;
      if (!task.downloadDone) {
        task.downloadDone = true;
        task.notify();
      }
      task.beginFinalize();
      await task.waitReadersDrained();
      if (!task.succeeded) {
        try {
          if (await task.partFile.exists()) await task.partFile.delete();
        } catch (_) {
          // 忽略。
        }
      }
      if (identical(_cacheTasks[task.cacheId], task)) {
        _cacheTasks.remove(task.cacheId);
      }
      task.markFinalized();
      task.notify();
    }
  }
}
