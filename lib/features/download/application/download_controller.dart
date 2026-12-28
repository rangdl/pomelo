import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../library/data/local_archive_service.dart';
import '../../library/presentation/local_library_providers.dart';
import '../../playback/application/source_resolver.dart';
import '../../playback/presentation/playback_providers.dart';
import '../../plugins/presentation/library_providers.dart';
import '../data/download_record_store.dart';
import '../data/proxy_download_engine.dart';
import '../domain/download_engine.dart';
import '../domain/download_task.dart';

/// 已下载记录持久化（测试可覆写为内存实现）。
final downloadRecordStoreProvider = Provider<DownloadRecordStore>(
  (ref) => DownloadRecordStore(),
);

/// 下载执行器（测试可覆写为假实现）。
final downloadEngineProvider = Provider<DownloadEngine>((ref) {
  final proxy = ref.watch(mediaProxyServerProvider);
  final archive = LocalArchiveService.instance;
  if (proxy == null || archive == null) {
    return const _UnavailableDownloadEngine();
  }
  return ProxyDownloadEngine(
    proxy: proxy,
    archive: archive,
    resolveRepo: () => ref.read(trackLibraryRepositoryProvider.future),
  );
});

/// 下载页状态：进行中的任务队列 + 已下载列表。
class DownloadState {
  const DownloadState({
    this.tasks = const <DownloadTask>[],
    this.downloaded = const <DownloadedTrack>[],
  });

  final List<DownloadTask> tasks;
  final List<DownloadedTrack> downloaded;

  /// 进行中（排队 / 下载中 / 暂停）的任务数。
  int get activeCount => tasks
      .where(
        (t) =>
            t.status == DownloadStatus.queued ||
            t.status == DownloadStatus.downloading ||
            t.status == DownloadStatus.paused,
      )
      .length;
}

class _CancelFlag {
  bool cancelled = false;
}

/// 离线下载队列与状态机。
///
/// - 并发上限 [maxConcurrent]（3）；
/// - 支持暂停 / 继续（暂停时保留 `.part`，继续时由代理 Range 续传）；
/// - 失败自动退避重试（[maxAttempts] 次，指数退避），也可手动重试；
/// - 取消会中止当前请求并丢弃残片；
/// - 完成后走现有归档逻辑入库，记录持久化到 [DownloadRecordStore]。
class DownloadController extends Notifier<DownloadState> {
  /// 同时下载的最大曲目数。
  static const int maxConcurrent = 3;

  /// 单曲最多尝试次数（含首次）。
  static const int maxAttempts = 3;

  /// 自动重试的退避基数（第 n 次失败后等待 base × 2^(n-1)）。
  static const Duration retryBaseDelay = Duration(milliseconds: 400);

  /// 进度刷新节流间隔，避免大文件下载时逐块重建界面。
  static const Duration progressThrottle = Duration(milliseconds: 100);

  final Map<String, _CancelFlag> _running = {};

  /// 每个 cacheKey 当前在跑的下载 future（取消时先等引擎收尾再删残片）。
  final Map<String, Future<void>> _runningFutures = {};
  final Map<String, Timer> _retryTimers = {};
  final Map<String, DateTime> _lastProgressAt = {};
  final Completer<void> _recordsReady = Completer<void>();

  @override
  DownloadState build() {
    ref.onDispose(() {
      for (final flag in _running.values) {
        flag.cancelled = true;
      }
      _running.clear();
      for (final timer in _retryTimers.values) {
        timer.cancel();
      }
      _retryTimers.clear();
      if (!_recordsReady.isCompleted) _recordsReady.complete();
    });
    unawaited(_loadRecords());
    return const DownloadState();
  }

  /// 已下载记录读取完成（测试等待用）。
  Future<void> get recordsLoaded => _recordsReady.future;

  Future<void> _loadRecords() async {
    try {
      final records = await ref.read(downloadRecordStoreProvider).load();
      if (!ref.mounted) return;
      state = DownloadState(tasks: state.tasks, downloaded: records);
    } catch (_) {
      // 读取失败按空列表处理。
    } finally {
      if (!_recordsReady.isCompleted) _recordsReady.complete();
    }
  }

  /// 把一批曲目加入下载队列（按指定音质），返回新排队/重新排队的数量。
  Future<int> enqueue(
    List<Track> tracks, {
    required AudioQuality quality,
  }) async {
    if (tracks.isEmpty) return 0;
    await recordsLoaded;
    if (!ref.mounted) return 0;
    final resolver = SourceResolver(ref);
    final downloadedKeys = {for (final d in state.downloaded) d.cacheKey};
    final next = List<DownloadTask>.of(state.tasks);
    var added = 0;
    for (final track in tracks) {
      final sourceTrack = onlineOnlyTrack(track);
      if (sourceTrack.trackSources.isEmpty) continue;
      final cacheKey = resolver.mediaKey(sourceTrack, quality);
      if (downloadedKeys.contains(cacheKey)) continue;
      final index = next.indexWhere((t) => t.cacheKey == cacheKey);
      if (index >= 0) {
        final existing = next[index];
        // 已暂停或失败的重新排队；排队中/下载中跳过，避免重复任务。
        if (existing.status == DownloadStatus.paused ||
            existing.status == DownloadStatus.failed) {
          _cancelRetryTimer(cacheKey);
          _running.remove(cacheKey)?.cancelled = true;
          next[index] = existing.copyWith(
            status: DownloadStatus.queued,
            clearError: true,
            attempts: 0,
          );
          added++;
        }
        continue;
      }
      next.add(
        DownloadTask(cacheKey: cacheKey, track: sourceTrack, quality: quality),
      );
      added++;
    }
    if (added == 0) return 0;
    state = DownloadState(tasks: next, downloaded: state.downloaded);
    _schedule();
    return added;
  }

  /// 暂停：进行中的请求立即中止，残片保留供继续时续传。
  void pause(String cacheKey) {
    final task = _taskOf(cacheKey);
    if (task == null || task.status == DownloadStatus.failed) return;
    _cancelRetryTimer(cacheKey);
    _running[cacheKey]?.cancelled = true;
    _updateTask(cacheKey, (t) => t.copyWith(status: DownloadStatus.paused));
  }

  /// 继续已暂停的任务。
  void resume(String cacheKey) {
    final task = _taskOf(cacheKey);
    if (task == null || task.status != DownloadStatus.paused) return;
    _cancelRetryTimer(cacheKey);
    _updateTask(
      cacheKey,
      (t) => t.copyWith(status: DownloadStatus.queued, clearError: true),
    );
    _schedule();
  }

  /// 手动重试失败的任务（重置尝试计数，立即排队）。
  void retry(String cacheKey) {
    final task = _taskOf(cacheKey);
    if (task == null) return;
    if (task.status == DownloadStatus.downloading ||
        task.status == DownloadStatus.queued) {
      return;
    }
    _cancelRetryTimer(cacheKey);
    _updateTask(
      cacheKey,
      (t) => t.copyWith(
        status: DownloadStatus.queued,
        clearError: true,
        attempts: 0,
      ),
    );
    _schedule();
  }

  /// 取消：中止请求、移出队列并丢弃残片。
  Future<void> cancel(String cacheKey) async {
    _cancelRetryTimer(cacheKey);
    final flag = _running.remove(cacheKey);
    flag?.cancelled = true;
    final running = _runningFutures[cacheKey];
    if (_taskOf(cacheKey) != null) {
      state = DownloadState(
        tasks: state.tasks.where((t) => t.cacheKey != cacheKey).toList(),
        downloaded: state.downloaded,
      );
    }
    _lastProgressAt.remove(cacheKey);
    final engine = ref.read(downloadEngineProvider);
    // 先等引擎收尾（关掉 `.part` 的文件句柄）再删：Windows 上删除仍被
    // 打开的句柄会失败，残片就会一直留在磁盘上。
    if (running != null) {
      try {
        await running;
      } catch (_) {
        // 引擎自己处理取消异常，这里只等它收尾。
      }
    }
    try {
      await engine.discardPartial(downloadCacheIdOf(cacheKey));
    } catch (_) {
      // 残片清理失败不影响取消本身。
    }
  }

  /// 删除一条已下载记录：移出本地媒体库，可选同时删除磁盘文件。
  Future<void> removeDownloaded(
    DownloadedTrack record, {
    required bool deleteFile,
  }) async {
    final engine = ref.read(downloadEngineProvider);
    final trackId = record.trackId;
    if (trackId != null && trackId > 0) {
      try {
        await engine.removeLocalSource(trackId, filePath: record.filePath);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '移除已下载曲目的本地来源失败',
          fields: {'trackId': '$trackId', 'kind': describeError(e)},
          exception: e,
        );
      }
    }
    if (deleteFile) {
      await engine.deleteFile(record.filePath);
    }
    if (!ref.mounted) return;
    state = DownloadState(
      tasks: state.tasks,
      downloaded: state.downloaded
          .where((d) => d.cacheKey != record.cacheKey)
          .toList(),
    );
    await _persistQuietly();
    _refreshLocalLibrary();
  }

  // ---------------------------------------------------------------------------
  // 队列调度
  // ---------------------------------------------------------------------------

  void _schedule() {
    while (_running.length < maxConcurrent) {
      final next = state.tasks
          .where(
            (t) =>
                t.status == DownloadStatus.queued &&
                !_running.containsKey(t.cacheKey),
          )
          .firstOrNull;
      if (next == null) break;
      _start(next);
    }
  }

  void _start(DownloadTask task) {
    final flag = _CancelFlag();
    _running[task.cacheKey] = flag;
    _updateTask(
      task.cacheKey,
      (t) => t.copyWith(status: DownloadStatus.downloading, clearError: true),
    );
    final future = _run(task.cacheKey, flag);
    _runningFutures[task.cacheKey] = future;
    unawaited(
      future
          .whenComplete(() {
            if (identical(_runningFutures[task.cacheKey], future)) {
              _runningFutures.remove(task.cacheKey);
            }
          })
          .catchError((Object _) {}),
    );
  }

  Future<void> _run(String cacheKey, _CancelFlag flag) async {
    final task = _taskOf(cacheKey);
    if (task == null) {
      if (identical(_running[cacheKey], flag)) _running.remove(cacheKey);
      _schedule();
      return;
    }
    final engine = ref.read(downloadEngineProvider);
    try {
      final artifact = await engine.download(
        cacheKey: cacheKey,
        cacheId: downloadCacheIdOf(cacheKey),
        track: task.track,
        quality: task.quality,
        onProgress: (received, total) => _onProgress(cacheKey, received, total),
        isCancelled: () => flag.cancelled,
      );
      if (flag.cancelled || !ref.mounted) return;
      await _complete(task, artifact);
    } on DownloadCancelledException {
      // 暂停或取消：状态已由 pause/cancel 设置，这里只收尾。
    } catch (e) {
      if (!flag.cancelled && ref.mounted) _handleFailure(task, e);
    } finally {
      if (identical(_running[cacheKey], flag)) _running.remove(cacheKey);
      if (ref.mounted) _schedule();
    }
  }

  Future<void> _complete(DownloadTask task, DownloadArtifact artifact) async {
    final record = DownloadedTrack(
      cacheKey: task.cacheKey,
      trackId: artifact.trackId ?? task.track.id,
      filePath: artifact.filePath,
      title: task.track.title,
      artists: task.track.artists,
      album: task.track.album,
      artwork: task.track.artwork,
      durationMs: task.track.duration?.inMilliseconds,
      quality: task.quality,
      sizeBytes: artifact.sizeBytes,
      completedAt: DateTime.now().millisecondsSinceEpoch,
    );
    state = DownloadState(
      tasks: state.tasks.where((t) => t.cacheKey != task.cacheKey).toList(),
      downloaded: [
        record,
        ...state.downloaded.where((d) => d.cacheKey != record.cacheKey),
      ],
    );
    _lastProgressAt.remove(task.cacheKey);
    await _persistQuietly();
    _refreshLocalLibrary();
  }

  void _onProgress(String cacheKey, int received, int? total) {
    final now = DateTime.now();
    final last = _lastProgressAt[cacheKey];
    final isFinal = total != null && total > 0 && received >= total;
    if (!isFinal && last != null && now.difference(last) < progressThrottle) {
      return;
    }
    _lastProgressAt[cacheKey] = now;
    _updateTask(cacheKey, (t) {
      if (t.status != DownloadStatus.downloading) return t;
      return t.copyWith(receivedBytes: received, totalBytes: total);
    });
  }

  void _handleFailure(DownloadTask task, Object error) {
    final message = error is DownloadFailure ? error.message : '$error';
    final retryable = error is DownloadFailure ? error.retryable : true;
    final attempts = task.attempts + 1;
    if (retryable && attempts < maxAttempts) {
      _updateTask(
        task.cacheKey,
        (t) => t.copyWith(
          status: DownloadStatus.failed,
          attempts: attempts,
          error: '$message，稍后自动重试',
        ),
      );
      final delay = retryBaseDelay * (1 << (attempts - 1));
      _cancelRetryTimer(task.cacheKey);
      _retryTimers[task.cacheKey] = Timer(delay, () {
        _retryTimers.remove(task.cacheKey);
        if (!ref.mounted) return;
        final current = _taskOf(task.cacheKey);
        if (current == null || current.status != DownloadStatus.failed) return;
        if (current.attempts != attempts) return;
        _updateTask(
          task.cacheKey,
          (t) => t.copyWith(status: DownloadStatus.queued, clearError: true),
        );
        _schedule();
      });
      return;
    }
    _updateTask(
      task.cacheKey,
      (t) => t.copyWith(
        status: DownloadStatus.failed,
        attempts: attempts,
        error: message,
      ),
    );
  }

  void _cancelRetryTimer(String cacheKey) {
    _retryTimers.remove(cacheKey)?.cancel();
  }

  DownloadTask? _taskOf(String cacheKey) =>
      state.tasks.where((t) => t.cacheKey == cacheKey).firstOrNull;

  void _updateTask(
    String cacheKey,
    DownloadTask Function(DownloadTask task) update,
  ) {
    if (!ref.mounted) return;
    final index = state.tasks.indexWhere((t) => t.cacheKey == cacheKey);
    if (index < 0) return;
    final next = List<DownloadTask>.of(state.tasks);
    next[index] = update(next[index]);
    state = DownloadState(tasks: next, downloaded: state.downloaded);
  }

  Future<void> _persistQuietly() async {
    try {
      await ref.read(downloadRecordStoreProvider).save(state.downloaded);
    } catch (_) {
      // 持久化失败不影响本次会话内展示。
    }
  }

  void _refreshLocalLibrary() {
    if (!ref.mounted) return;
    ref.read(localLibraryRevisionProvider.notifier).bump();
    ref.invalidate(localAlbumsProvider);
    ref.invalidate(localArtistsProvider);
    ref.invalidate(localGenresProvider);
  }
}

final downloadControllerProvider =
    NotifierProvider<DownloadController, DownloadState>(DownloadController.new);

class _UnavailableDownloadEngine implements DownloadEngine {
  const _UnavailableDownloadEngine();

  @override
  Future<DownloadArtifact> download({
    required String cacheKey,
    required String cacheId,
    required Track track,
    required AudioQuality quality,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  }) async {
    throw const DownloadFailure('下载服务未就绪');
  }

  @override
  Future<void> discardPartial(String cacheId) async {}

  @override
  Future<void> deleteFile(String path) async {}

  @override
  Future<bool> removeLocalSource(int trackId, {String? filePath}) async =>
      false;
}
