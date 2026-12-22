part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension ArchiveBridgeExt on MediaProxyServer {
  /// 释放归档认领标记（归档失败时由归档服务调用，允许下次请求重试）。
  void releaseArchiveClaim(String cacheId) {
    _archiveClaimed.remove(cacheId);
  }

  /// 尝试触发归档认领。
  void _maybeClaimArchive(
    String? cacheKey,
    String cacheId,
    File file,
    String? contentType,
  ) {
    final handler = onAudioCached;
    if (handler == null || cacheKey == null || cacheKey.isEmpty) return;
    if (!_archiveClaimed.add(cacheId)) return;
    var claimed = false;
    try {
      claimed = handler(cacheKey, cacheId, file, contentType);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '音频归档认领回调失败，保留缓存',
        fields: {'cacheKey': cacheKey, 'kind': describeError(e)},
        exception: e,
      );
    }
    if (!claimed) _archiveClaimed.remove(cacheId);
  }

  /// 把原曲目代理地址对应的缓存条目改指向归档后的本地文件。
  ///
  /// 归档会把缓存文件移进本地音乐库；正在播放的播放器后续 seek 仍会请求
  /// 原来那条 `/media?type=track|library&...` 地址，若不改指向就会 404。
  /// 改指向后同一地址继续由本地归档文件提供 Range 服务；进程重启后由
  /// 曲目的本地来源（`type=local`）接替，不影响重新点播。
  void switchToLocalFile(String cacheKey, String localPath) {
    _localOverrides.remove(cacheKey);
    _localOverrides[cacheKey] = localPath;
    while (_localOverrides.length > MediaProxyServer._maxLocalOverrides) {
      _localOverrides.remove(_localOverrides.keys.first);
    }
  }

  /// 延迟删除已归档的音频缓存副本（「边听边存」用）。
  ///
  /// 归档回调把缓存文件移进本地库后，如果此刻播放器还在读这个文件（正在
  /// 播放的那一首），立刻删会打断当前播放。这里等该 cacheId 的活跃读取
  /// 全部结束后再删；没有活跃读取时立即删。
  ///
  /// 删除后同步更新缓存索引，保证「缓存占用」立刻反映实际磁盘占用。
  Future<void> deleteCachedAudioWhenIdle(String cacheId) async {
    final file = _audioFile(cacheId);
    final task = _cacheTasks[cacheId];
    if (task != null) {
      // 任务还在收尾时等它彻底结束，避免和 rename / 清理抢同一个文件。
      await task.archiveDone;
    }
    await _audioReaders(cacheId);
    try {
      if (await file.exists()) await file.delete();
      final part = File('${file.path}.part');
      final meta = File('${part.path}.meta');
      if (await part.exists()) await part.delete();
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '删除已归档的音频缓存副本失败',
        fields: {'cacheId': cacheId, 'kind': describeError(e)},
      );
    }
    _cacheIndex?.remove(cacheId);
    await _cacheIndex?.flushNow();
  }

  void _enterAudioRead(String cacheId) {
    _activeAudioReaders[cacheId] = (_activeAudioReaders[cacheId] ?? 0) + 1;
  }

  void _leaveAudioRead(String cacheId) {
    final left = (_activeAudioReaders[cacheId] ?? 1) - 1;
    if (left > 0) {
      _activeAudioReaders[cacheId] = left;
      return;
    }
    _activeAudioReaders.remove(cacheId);
    final waiters = _audioReaderWaiters.remove(cacheId);
    if (waiters == null) return;
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> _audioReaders(String cacheId) async {
    while ((_activeAudioReaders[cacheId] ?? 0) > 0) {
      final completer = Completer<void>();
      (_audioReaderWaiters[cacheId] ??= []).add(completer);
      await completer.future;
    }
  }

  /// 按缓存键取当前曲目（归档入库用）。
  ///
  /// 请求处理时已按 URL 里的音乐信息还原曲目并写入运行期上下文，因此
  /// 长时间后台 / 条目被挤出 / 进程重启后仍能拿到曲目。
  Track? trackForCacheKey(String cacheKey) => _tracks[cacheKey]?.item;
}
