import 'dart:async';
import 'dart:io';

import 'media_proxy_models.dart';

/// 一次独立运行的音频缓存任务（按 cacheId 单飞）。
///
/// 缓存不再由播放器那一条 HTTP 请求顺带写盘，而是独立跑：
/// 请求到达时若还没有完整缓存，就启动（或复用）这个任务；请求侧只从
/// `.part` 读已下载的部分，没下到就等它下到。播放器断开、切歌、seek
/// 都不影响任务本身——任务会一直把整首拉完、校验后归档。
class AudioCacheTask {
  AudioCacheTask({
    required this.cacheId,
    required this.cacheKey,
    required this.entry,
    required this.partFile,
    required this.audioFile,
  });

  final String cacheId;
  final String? cacheKey;
  final RemoteEntry entry;
  final File partFile;
  final File audioFile;

  /// 取链后的上游地址与请求头（Range 超时回退透传时要用）。
  String? url;
  Map<String, String>? headers;

  /// 上游已返回可缓存的 200 音频响应，[totalLength]/[contentType] 可用。
  bool headersReady = false;

  /// 已写入 `.part` 的字节数；只有写盘完成的字节才计入。
  int downloadedBytes = 0;

  /// 上游声明的总长度；chunked 等未知长度时为 null。
  int? totalLength;

  /// 上游响应类型（流式返回给客户端用）。
  String? contentType;

  /// 下载循环是否已经结束（成功、失败或取消）。
  bool downloadDone = false;

  /// 是否成功归档为 `.audio`。
  bool succeeded = false;

  /// 是否因链接过期而失败。
  bool linkExpired = false;

  /// 是否因取链失败而失败。
  bool resolveFailed = false;

  /// 本次取链失败的原始原因；随 [ResolveFailedProgress] 上报给播放层。
  Object? resolveError;

  /// 上游不可缓存时，透传回退要用的地址与请求头。
  String? fallbackUrl;
  Map<String, String>? fallbackHeaders;

  /// 是否被主动取消（清除/淘汰缓存时）。
  bool cancelled = false;

  HttpClient? client;

  bool _finalizing = false;
  bool _finalized = false;
  final Completer<void> _finalizedCompleter = Completer<void>();
  final Completer<void> _archiveCompleter = Completer<void>();
  int _readers = 0;
  final List<Completer<void>> _drainedWaiters = [];
  final List<Completer<void>> _changeWaiters = [];

  /// 进入收尾（`.part` 已写完、不再接受新读者）时完成。
  Future<void> get finalized => _finalizedCompleter.future;

  /// 整个任务收尾完成（rename / 删除 `.part` 均已落定）时完成。
  Future<void> get archiveDone => _archiveCompleter.future;

  bool get isFinalized => _finalized;

  void notify() {
    if (_changeWaiters.isEmpty) return;
    final waiters = List<Completer<void>>.of(_changeWaiters);
    _changeWaiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  /// 等下一次进度/状态变化（用于整段流式输出等待新数据）。
  Future<void> nextChange() {
    if (downloadDone) return Future<void>.value();
    final completer = Completer<void>();
    _changeWaiters.add(completer);
    return completer.future;
  }

  Future<void> waitForHeaders({Duration? timeout}) => waitUntil(
    () => headersReady || downloadDone || resolveFailed || linkExpired,
    timeout: timeout,
  );

  Future<bool> waitForBytes(int needed, {Duration? timeout}) => waitUntil(
    () => downloadedBytes >= needed || downloadDone,
    timeout: timeout,
  );

  Future<void> waitDownloadDone() => waitUntil(() => downloadDone);

  Future<bool> waitUntil(bool Function() condition, {Duration? timeout}) async {
    if (condition()) return true;
    if (timeout == null) {
      while (!condition()) {
        await nextChange();
      }
      return true;
    }
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return condition();
      try {
        await nextChange().timeout(remaining);
      } on TimeoutException {
        return condition();
      }
    }
    return true;
  }

  /// 请求侧要读 `.part` 时先占一个读租约，任务收尾会等所有读者释放
  /// 后再 rename/删除（Windows 上打开中的文件无法改名或删除）。
  bool acquireReader() {
    if (_finalizing || _finalized) return false;
    _readers++;
    return true;
  }

  void releaseReader() {
    if (_readers > 0) _readers--;
    if (_readers == 0 && _drainedWaiters.isNotEmpty) {
      final waiters = List<Completer<void>>.of(_drainedWaiters);
      _drainedWaiters.clear();
      for (final waiter in waiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
    }
  }

  /// 进入收尾阶段：不再接受新的读者，并通知等待「收尾开始」的请求
  /// 重新判断走正式缓存还是透传（此时 `.part` 已写完、不再变化）。
  void beginFinalize() {
    _finalizing = true;
    if (!_finalizedCompleter.isCompleted) _finalizedCompleter.complete();
  }

  Future<void> waitReadersDrained() async {
    while (_readers > 0) {
      final completer = Completer<void>();
      _drainedWaiters.add(completer);
      await completer.future;
    }
  }

  void markFinalized() {
    _finalized = true;
    if (!_archiveCompleter.isCompleted) _archiveCompleter.complete();
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    notify();
    client?.close(force: true);
  }
}
