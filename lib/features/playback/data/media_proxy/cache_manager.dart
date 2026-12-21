part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension CacheManagerExt on MediaProxyServer {
  /// 当前缓存占用（音频 / 封面）。
  ///
  /// 优先用索引汇总；索引为空或尚未建立时回退目录扫描，保证升级后的
  /// 老缓存也能算出占用。
  Future<MediaCacheUsage> usage() async {
    final index = _cacheIndex;
    if (index != null && index.count > 0) {
      return MediaCacheUsage(
        audioBytes: index.totalBytes(kind: 'audio'),
        coverBytes: index.totalBytes(kind: 'cover'),
      );
    }
    return MediaCacheUsage(
      audioBytes: await _dirSize(_audioDir),
      coverBytes: await _dirSize(_coverDir),
    );
  }

  Future<void> clearAudioCache() async {
    // 先取消并等运行中的缓存任务收尾，否则任务可能在清空目录后又把
    // `.part` 改名写回正式缓存。
    final tasks = _cacheTasks.values.toList();
    for (final task in tasks) {
      task.cancel();
    }
    await Future.wait(tasks.map((t) => t.finalized));
    await _clearDir(_audioDir);
    _cacheIndex?.clear();
    await _cacheIndex?.flushNow();
  }

  Future<void> clearCoverCache() async {
    await _clearDir(_coverDir);
    _cacheIndex?.clear();
    await _cacheIndex?.flushNow();
  }

  Future<int> _dirSize(Directory dir) async {
    try {
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {
            // 正被写入/删除的文件跳过。
          }
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _clearDir(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '清理缓存目录失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 超过上限时按「最久未使用」删除缓存，直到降到上限的 90%。
  ///
  /// 单飞：并发下载会同时触发清理，重复遍历+删除既慢又可能互相干扰。
  Future<void> enforceLimit() {
    final running = _enforceFuture;
    if (running != null) return running;
    final future = _doEnforceLimit().whenComplete(() => _enforceFuture = null);
    _enforceFuture = future;
    return future;
  }

  Future<void> _doEnforceLimit() async {
    if (maxCacheBytes <= 0) return;
    try {
      final target = (maxCacheBytes * 0.9).round();
      final index = _cacheIndex;
      if (index != null && index.count > 0) {
        final total = index.totalBytes();
        if (total <= maxCacheBytes) return;
        final victims = index.victimsToFit(target);
        for (final cacheId in victims) {
          final entry = index.entry(cacheId);
          final file = entry?.kind == 'cover'
              ? File('${_coverDir.path}${Platform.pathSeparator}$cacheId')
              : _audioFile(cacheId);
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {
            // 删除失败也继续删后面的，避免一项卡住整个清理。
          }
          index.remove(cacheId);
        }
        await index.flushNow();
        return;
      }
      // 索引不可用（首次启动 / 文件损坏）：回退目录扫描。
      final infos = <({File file, int length, DateTime modified})>[];
      var total = 0;
      final now = DateTime.now();
      for (final dir in [_audioDir, _coverDir]) {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(recursive: true)) {
          if (entity is! File) continue;
          // 下载中的临时文件：`<cacheId>.audio.part`。
          // 旧版本用过 `.downloading` 与 `.downloading.<stamp>.tmp`，一并识别，
          // 让升级后残留的旧文件也能被清理掉。
          final name = entity.path;
          final isPart =
              name.endsWith('.part') ||
              name.endsWith('.downloading') ||
              (name.contains('.downloading.') && name.endsWith('.tmp'));
          try {
            final length = await entity.length();
            final modified = await entity.lastModified();
            // 残片也要计入总量：频繁切歌/拖动会留下大量残片，
            // 不计入的话用户设的缓存上限形同虚设。
            if (isPart) {
              // 过旧的残片直接删掉（不会再有请求认领它）。
              if (now.difference(modified) > MediaProxyServer._partTtl) {
                await entity.delete();
                continue;
              }
            }
            infos.add((file: entity, length: length, modified: modified));
            total += length;
          } catch (_) {
            // 忽略读取失败的文件。
          }
        }
      }
      if (total <= maxCacheBytes) return;
      infos.sort((a, b) => a.modified.compareTo(b.modified));
      for (final info in infos) {
        if (total <= target) break;
        try {
          await info.file.delete();
          total -= info.length;
        } catch (_) {
          // 忽略删除失败。
        }
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '清理缓存上限失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 清理过期 / 超量的登记条目（Map 按插入顺序，头部即最久未用）。
  void _pruneEntries() {
    if (_entries.isEmpty) return;
    final now = DateTime.now();
    _entries.removeWhere(
      (_, entry) => now.difference(entry.lastUsed) > MediaProxyServer._entryTtl,
    );
    while (_entries.length > MediaProxyServer._maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    // 反查表与曲目登记随 entry 一并清理，避免长时间运行下无界增长。
    // token 由 _hash(cacheKey) 得出；local 路径用 _hash('local:$cacheKey')。
    _tokenToKey.removeWhere(
      (token, key) =>
          !_entries.containsKey(token) && !_entries.containsKey(_hash(key)),
    );
    _tracks.removeWhere((key, _) {
      final hasStream = _entries.containsKey(_hash(key));
      final hasLocal = _entries.containsKey(_hash('local:$key'));
      return !hasStream && !hasLocal;
    });
    // 封面失败负缓存：只保留仍在 TTL 窗口内的记录。
    _coverFailures.removeWhere(
      (_, at) => now.difference(at) > MediaProxyServer._coverFailureTtl * 2,
    );
    _coverTransientFailures.removeWhere(
      (_, at) => now.difference(at) > MediaProxyServer._coverFailureTtl * 2,
    );
  }

  /// 清掉某首歌的音频缓存（播放失败重试前调用）。
  ///
  /// 上次边播边存可能因中断留下残片；不清掉会一直读到坏文件。
  Future<void> evictAudio(String cacheKey) async {
    final cacheId = _hash('audio:$cacheKey');
    final task = _cacheTasks[cacheId];
    if (task != null) {
      task.cancel();
      await task.finalized;
    }
    final file = File(
      '${_audioDir.path}${Platform.pathSeparator}$cacheId.audio',
    );
    try {
      if (await file.exists()) await file.delete();
      // 残片一并清掉：否则下次播放会拿这个坏残片当续传起点。
      final part = File('${file.path}.part');
      final meta = File('${part.path}.meta');
      if (await part.exists()) await part.delete();
      if (await meta.exists()) await meta.delete();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '清除音频缓存失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }
}
