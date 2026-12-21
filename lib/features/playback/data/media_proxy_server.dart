import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../filesource/domain/file_source.dart';

// 链接缓存已拆到独立文件，这里重新导出：调用方无需同时改 import。
import 'media_link_cache.dart';
import 'media_cache_index.dart';
export 'media_link_cache.dart';
import 'media_proxy_http_utils.dart';
import 'resolve_failure_counter.dart';
import '../../../shared/media/media_contract.dart';
import '../../../shared/models/track.dart';

/// 代理取流回调：按文件源 id + 相对路径读取字节区间。
///
/// 由上层注入（文件源仓库不在代理层依赖）。返回 null 表示文件源不存在或
/// 文件不可读；`range` 为空表示整文件。
typedef FileSourceReadHandler = Future<FileRangeStream?> Function(
  int fileSourceId,
  String path, {
  ByteRange? range,
});

/// 文件源元数据回调：按文件源 id + 相对路径取元数据（不存在返回 null）。
///
/// 注入后代理先 stat 拿总长度，再只发一次带 Range 的读取，避免为了探测
/// 总长度把整文件流打开一遍（WebDAV 会因此多下一遍整文件）。
typedef FileSourceStatHandler = Future<FileEntry?> Function(
  int fileSourceId,
  String path,
);

/// 本地代理实现的封面地址改写函数。
///
/// 在 `main.dart` 启动代理后注入 [artworkUrlRewriter]：
/// `shared/` 侧只认识这个函数类型，不认识 [MediaProxyServer]。
String? rewriteArtworkUrl(String url) =>
    MediaProxyServer.instance?.coverUrl(url);

/// 一个登记在本地服务里的远端资源。
class _RemoteEntry {
  _RemoteEntry({
    required this.url,
    required this.cacheId,
    this.headers,
    this.contentType,
    this.localOnly = false,
    this.cacheKey,
    this.localPath,
    this.fileSourceId,
    this.filePath,
    this.startMs = 0,
    this.endMs,
  }) : lastUsed = DateTime.now();

  final String url;

  /// 磁盘缓存文件名（音频按曲目稳定、封面按远端地址稳定）。
  final String cacheId;
  final Map<String, String>? headers;

  /// 已知的 MIME（来自缓存时的上游响应）；仅在纯本地命中时使用。
  /// 落盘成功时回写，避免本地命中一律猜成 audio/mpeg。
  String? contentType;

  /// 只从本地读，绝不回源（已完整落盘的音频）。
  final bool localOnly;

  /// 曲目缓存键（新式虚拟路径才有，用于淘汰链接缓存 / 上报进度）。
  final String? cacheKey;

  /// 本地音乐库归档文件的绝对路径。
  ///
  /// 「边听边存」把缓存归档进用户目录后，播放器仍然只认 127.0.0.1 的代理
  /// 地址（以后 DLNA 也需要 HTTP 源），由代理直接读这个文件提供 Range 服务。
  /// 与 [cacheId] 二选一：非空时优先读它。
  final String? localPath;

  /// 文件源来源：文件源 id 与相对路径（`files.path`），由代理调用
  /// `FileSource.openRead` 转发 Range 流。
  final int? fileSourceId;
  final String? filePath;

  /// CUE 分轨区间（毫秒）；非 CUE 为 0 / null。
  final int startMs;
  final int? endMs;

  /// 是否文件源来源。
  bool get isFileSource => fileSourceId != null && (filePath ?? '').isNotEmpty;

  /// 最近一次被请求的时间（LRU 淘汰用）。
  DateTime lastUsed;
}

/// 代理端反查到的曲目：只带取链需要的最小信息。
class _TrackRef {
  const _TrackRef({
    required this.item,
    required this.quality,
    this.auto = false,
  });

  final Track item;
  final String quality;

  /// 是否为「顺序播放自动切歌」触发的取链。
  ///
  /// 连续失败计数只对这种场景生效：用户手动点播失败不该把整条队列停掉。
  /// 代理自己取链时就知道这一点，不必再让播放器事后补报。
  final bool auto;
}

/// 一次独立运行的音频缓存任务（按 cacheId 单飞）。
///
/// 缓存不再由播放器那一条 HTTP 请求顺带写盘，而是独立跑：
/// 请求到达时若还没有完整缓存，就启动（或复用）这个任务；请求侧只从
/// `.part` 读已下载的部分，没下到就等它下到。播放器断开、切歌、seek
/// 都不影响任务本身——任务会一直把整首拉完、校验后归档。
class _AudioCacheTask {
  _AudioCacheTask({
    required this.cacheId,
    required this.cacheKey,
    required this.entry,
    required this.partFile,
    required this.audioFile,
  });

  final String cacheId;
  final String? cacheKey;
  final _RemoteEntry entry;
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

  Future<void> waitForHeaders() => waitUntil(
    () => headersReady || downloadDone || resolveFailed || linkExpired,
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

/// 一次取链结果（代理只关心「能播的地址 + 必要的请求头」）。
class ProxiedSource {
  const ProxiedSource(
    this.url, [
    this.headers,
    this.cacheable = true,
    this.actualQuality,
  ]);

  final String url;
  final Map<String, String>? headers;

  /// 是否允许写入宿主链接缓存：插件声明 `cacheControl: "no-store"` 时为 false。
  final bool cacheable;

  /// 插件回填的实际音质（降级后可能低于请求档位）；未声明时为 null。
  ///
  /// 音频缓存键用它替代请求档位，避免「请求无损但只拿到 320k」时把低档
  /// 内容缓存到无损键下。链接缓存仍按请求档位建键，保证命中稳定。
  final String? actualQuality;
}

/// 缓存命中情况，用于 UI 显示「加载缓存」之类的文案。
enum MediaCacheHit {
  /// 音频文件已完整落盘，直接本地播放。
  file,

  /// 命中播放链接缓存，正在向上游请求。
  link,
}

/// 代理取链解析器：把「取链 + 兜底」下沉到代理层时由上层注入。
///
/// [onProgress] 用于上报阶段文案（如「兜底流程启动，当前尝试 XXX」）。
typedef MediaTrackResolver = Future<ProxiedSource?> Function(
  Track item,
  String quality, {
  required void Function(MediaResolveProgress progress) onProgress,
});

/// 取链过程中的进度，供 UI 展示。
///
/// 这些进度**统一由代理上报**：播放器不知道一首歌是命中缓存、走链接缓存
/// 还是现取链，也不该自己猜。代理是唯一知道「这一请求走到了哪一步」的层，
/// 文案就由它给出。
sealed class MediaResolveProgress {
  const MediaResolveProgress();
}

/// 命中本地完整缓存，直接读盘。
class CacheFileProgress extends MediaResolveProgress {
  const CacheFileProgress();
}

/// 命中播放链接缓存，正在向上游请求。
class CacheLinkProgress extends MediaResolveProgress {
  const CacheLinkProgress();
}

/// 上游判定链接过期，准备重新取链。
class LinkExpiredProgress extends MediaResolveProgress {
  const LinkExpiredProgress();
}

/// 正在尝试某个插件取链（兜底时带上插件名）。
class ResolvingProgress extends MediaResolveProgress {
  const ResolvingProgress({this.pluginName, this.index, this.total});

  final String? pluginName;
  final int? index;
  final int? total;
}

/// 取链彻底失败（兜底全走完仍拿不到地址）。
class ResolveFailedProgress extends MediaResolveProgress {
  const ResolveFailedProgress();
}

/// 本地媒体代理服务。
///
/// 播放器与封面统一指向 `http://127.0.0.1:<port>/...`，由服务端负责：
///   - 带上音源要求的防盗链头去远端取流（播放器不接触这些头）；
///   - 音频边播边存（完整 200 响应落盘，下次同曲直接读本地）；
///   - 支持 Range 断点/拖动，保证 seek 可用；
///   - 封面下载并落盘缓存。
class MediaProxyServer {
  MediaProxyServer._(this._server, this._root, this._secret);

  /// 由 main() 启动后注入；未启动时为 null（回退到直连远端地址）。
  static MediaProxyServer? instance;

  /// 每个进程随机生成的路径口令。
  ///
  /// 服务只监听 127.0.0.1，但本机其它程序仍可访问；URL 里带上不可猜的随机段
  /// 后，外部程序拿不到口令就无法借用代理（也无法读取缓存）。
  final String _secret;

  final HttpServer _server;
  final Directory _root;
  final Map<String, _RemoteEntry> _entries = {};

  /// 登记条目的存活时间：超过后不再复用，避免长时间运行后无限增长。
  static const Duration _entryTtl = Duration(hours: 6);

  /// 内存里最多保留的登记条目数。
  static const int _maxEntries = 256;

  /// 边播边存少于该字节数视为不可用（避免把错误页落盘当音频）。
  static const int _minAudioBytes = 1024;
  static const int _minCoverBytes = 128;

  /// 上游「多久没数据」算超时，避免连接挂在半死不活的 CDN 上。
  static const Duration _readTimeout = Duration(seconds: 20);

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  /// 缓存上限（字节），0 表示不限制。
  int maxCacheBytes = 0;

  /// 缓存访问索引（LRU）。启动时在 [start] 里打开；打不开时为 null，
  /// 清理回退到目录扫描。
  MediaCacheIndex? _cacheIndex;

  /// 是否接受证书异常的连接（用户可在设置里开启）。
  ///
  /// 个别 CDN 证书与域名不匹配，严格校验下封面/音频全部失败。默认关闭；
  /// 开启后仍加密传输，只是不校验证书链，代价是挡不住中间人。
  bool allowInvalidCertificate = false;

  /// 上游判定「播放链接已过期」时的回调。
  ///
  /// [cacheKey] 是曲目的稳定缓存键（[registerTrack] 登记的曲目才有，
  /// [streamUrl] 路径为 null）；[cacheId] 是磁盘缓存文件名。
  /// 调用方必须用 [cacheKey] 定位曲目，不能拿「当前正在播放的曲目」代替——
  /// 旧曲迟到的回调会把新曲的缓存误删。
  void Function(String? cacheKey, String cacheId)? onLinkExpired;

  Directory get _audioDir =>
      Directory('${_root.path}${Platform.pathSeparator}audio');
  Directory get _coverDir =>
      Directory('${_root.path}${Platform.pathSeparator}cover');

  /// 封面并发上限。
  ///
  /// iOS 上同时发起 6~10 个到同一 CDN 的新建连接会被系统网络栈拒绝，
  /// 表现为同一毫秒成批的 `SocketException`（日志里「封面下载异常
  /// kind=连接失败」）。列表滚动 + 切歌预取很容易瞬间打满，所以这里
  /// 把封面请求串到一个小并发池里。
  static const int _maxCoverConcurrency = 3;
  int _coverInFlight = 0;
  final List<Completer<void>> _coverWaiters = [];

  Future<void> _acquireCoverSlot() async {
    if (_coverInFlight < _maxCoverConcurrency) {
      _coverInFlight++;
      return;
    }
    final waiter = Completer<void>();
    _coverWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseCoverSlot() {
    if (_coverWaiters.isNotEmpty) {
      // 直接把名额交给下一个等待者，避免「先减再加」被插队。
      _coverWaiters.removeAt(0).complete();
      return;
    }
    if (_coverInFlight > 0) _coverInFlight--;
  }

  /// 新建 HttpClient。
  ///
  /// 默认严格校验证书。用户可在设置里选择放宽（`allowInvalidCertificate`）：
  /// 部分音源 CDN 证书与域名不匹配，不放宽会表现为封面全空、个别音源播不了。
  /// 这是安全取舍，所以做成开关而不是宿主写死，并在设置页写清代价。
  HttpClient _newHttpClient({int timeoutSeconds = 15}) {
    final client = HttpClient()
      ..connectionTimeout = Duration(seconds: timeoutSeconds)
      ..idleTimeout = const Duration(seconds: 15);
    if (allowInvalidCertificate) {
      client.badCertificateCallback = (cert, host, port) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '已放行证书异常的连接',
          fields: {'host': host, 'port': '$port', 'subject': cert.subject},
        );
        return true;
      };
    }
    return client;
  }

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

  Future<void>? _enforceFuture;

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

  /// 未完成的 `.downloading` 残片保留多久后清理。
  static const Duration _partTtl = Duration(hours: 24);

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
              if (now.difference(modified) > _partTtl) {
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

  static Future<MediaProxyServer?> start() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final root = Directory('${dir.path}${Platform.pathSeparator}media_cache');
      await root.create(recursive: true);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      // 空闲连接及时回收：播放器会反复开 Range 请求，keep-alive 连接堆积
      // 在 iOS 上会耗尽进程文件句柄（报 "Too many open files"）。
      server.idleTimeout = const Duration(seconds: 5);
      // 每次启动重新生成口令：旧链接立即失效，外部程序无法长期借用代理。
      final random = Random.secure();
      final secret = base64Url
          .encode(List<int>.generate(18, (_) => random.nextInt(256)))
          .replaceAll('=', '');
      final proxy = MediaProxyServer._(server, root, secret);
      try {
        proxy._cacheIndex = await MediaCacheIndex.open(
          File('${root.path}${Platform.pathSeparator}cache_index.json'),
        );
      } catch (_) {
        proxy._cacheIndex = null;
      }
      server.listen(
        proxy._handle,
        onError: (Object error) => AppLogger.instance.error(
          LogModule.proxy,
          '媒体服务异常',
          fields: {'kind': describeError(error)},
          exception: error,
        ),
      );
      AppLogger.instance.info(
        LogModule.proxy,
        '媒体服务已启动',
        fields: {'port': '${server.port}'},
      );
      return proxy;
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '媒体服务启动失败，回退直连',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 登记音频源，返回本地播放地址。
  ///
  /// [cacheKey] 需按「曲目 + 音质」稳定，保证换一次签名地址仍命中同一份缓存。
  String streamUrl(
    String cacheKey,
    String remoteUrl,
    Map<String, String>? headers,
  ) {
    final token = _hash(cacheKey);
    _entries[token] = _RemoteEntry(
      url: remoteUrl,
      headers: headers,
      cacheId: _hash('audio:$cacheKey'),
    );
    _pruneEntries();
    return '$baseUrl/$_secret/stream/$token';
  }

  /// 登记一首歌，返回稳定的本地播放地址。
  ///
  /// 地址只由 cacheKey 决定，与远端 URL 无关：播放器拿到的永远是一条
  /// 虚拟路径，真正的「查缓存 → 查链接 → 取链 → 兜底」都在代理内部完成，
  /// 由 [trackResolver] 负责。
  ///
  /// [auto] 标记本次是「顺序播放自动切歌」引出的：连续取链失败计数只统计
  /// 这种场景。重播、重试仍是同一次自动播放，照常传 true——同一首的多次
  /// 取链由 [ResolveFailureCounter] 去重，不会重复计数。
  String registerTrack(
    String cacheKey, {
    required Track item,
    required String quality,
    bool auto = false,
  }) {
    _tracks[cacheKey] = _TrackRef(item: item, quality: quality, auto: auto);
    final token = _hash(cacheKey);
    _tokenToKey[token] = cacheKey;
    final cacheId = _hash('audio:$cacheKey');
    // 已完整落盘就立刻登记成「纯本地」，连链接都不用查。
    _entries[token] = _RemoteEntry(
      url: '',
      cacheId: cacheId,
      localOnly: _hasContentSync(_audioFile(cacheId)),
      cacheKey: cacheKey,
    );
    _pruneEntries();
    return '$baseUrl/$_secret/stream/$token';
  }

  /// 待解析的曲目信息（由 [registerTrack] 登记，取链时反查）。
  final Map<String, _TrackRef> _tracks = {};

  /// token → cacheKey，供 `/stream/<token>` 反查曲目。
  final Map<String, String> _tokenToKey = {};

  String? _keyOf(String token) => _tokenToKey[token];

  /// 取链解析器：由上层注入（复用插件的取链与兜底逻辑）。
  MediaTrackResolver? trackResolver;

  /// 文件源读取器：由上层注入（按 `file_sources` 构建 `FileSource` 并读取
  /// 字节区间）。代理不依赖 Riverpod，也不认识插件/文件源仓库。
  FileSourceReadHandler? fileSourceReader;

  /// 文件源元数据读取器：由上层注入。注入后代理不再用整文件流探测总长度。
  FileSourceStatHandler? fileSourceStat;

  /// 连续「自动连播取链失败」计数。
  ///
  /// 放在代理里而不是播放器：取链整体在代理完成，播放器拿到的只是本地
  /// 地址，它既不知道取链发生过、也无从判断失败了几首。真正见过失败的是
  /// [_doResolveRemote]，计数就该留在它旁边。
  final ResolveFailureCounter resolveFailures = ResolveFailureCounter();

  /// 连续失败多少首后停止（0 = 失败即停，不再往后跳）。由上层按设置同步。
  int consecutiveFailureLimit = 3;

  /// 连续失败达到 [consecutiveFailureLimit] 时的回调。
  ///
  /// 代理只负责「计数到了」，停播与否的 UI 决策留给上层——代理不该认识
  /// Riverpod 与播放器。
  void Function(int limit)? onResolveFailuresExhausted;

  /// 缓存命中情况回调（用于 UI 上报「加载缓存」等文案）。
  void Function(String cacheKey, MediaCacheHit hit)? onCacheHit;

  /// 音频完整落盘（或被命中）时的归档认领回调（「边听边存」用）。
  ///
  /// 返回 `true` 表示上层已认领：会把文件写标签、移入本地音乐库并删除
  /// 缓存副本。返回 `false`（例如开关关闭、找不到曲目）时代理保持原行为。
  ///
  /// 同一缓存文件只认领一次；认领失败（返回 false）不记已认领，之后还有
  /// 机会再触发（例如用户随后打开了开关）。
  bool Function(
    String cacheKey,
    String cacheId,
    File audioFile,
    String? contentType,
  )?
  onAudioCached;

  /// 已认领归档的 cacheId（避免每次 Range 请求都重复触发）。
  final Set<String> _archiveClaimed = {};

  /// 音频归档成功后的回调（「边听边存」用）。
  ///
  /// 归档服务把本地来源写进媒体库后，把最新的曲目实体传回来；播放层据此
  /// 刷新内存中的队列与当前曲目，避免下次重播时还拿着没有本地来源的旧对象
  /// 重新下载一遍。
  void Function(String cacheKey, Track track)? onAudioArchived;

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

  /// 按缓存键取代理登记时的曲目（归档入库用）。
  Track? trackForCacheKey(String cacheKey) => _tracks[cacheKey]?.item;

  /// 等该缓存文件的活跃读取全部结束（写标签 / 移动文件前调用）。
  Future<void> waitAudioIdle(String cacheId) async {
    final task = _cacheTasks[cacheId];
    if (task != null) await task.archiveDone;
    await _audioReaders(cacheId);
  }

  /// 把 `/stream/<token>` 对应的缓存条目改指向归档后的本地文件。
  ///
  /// 归档会把缓存文件移进本地音乐库；正在播放的播放器后续 seek 仍会请求
  /// 原来那条 `/stream/<token>` 地址，若不改指向就会 404。改指向后同一
  /// token 继续由本地归档文件提供 Range 服务。
  void switchToLocalFile(String cacheKey, String localPath) {
    final token = _hash(cacheKey);
    final existing = _entries[token];
    if (existing == null) return;
    _entries[token] = _RemoteEntry(
      url: '',
      cacheId: existing.cacheId,
      contentType: existing.contentType,
      localOnly: true,
      cacheKey: cacheKey,
      localPath: localPath,
    );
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

  /// 活跃读取计数：同一缓存文件被多个 Range / 整段请求同时读时累计。
  final Map<String, int> _activeAudioReaders = {};
  final Map<String, List<Completer<void>>> _audioReaderWaiters = {};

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

  /// 为本地音乐库里的音频文件登记一个代理地址。
  ///
  /// 返回 null 表示文件不存在或代理不可用。同一路径复用同一个 token，
  /// 播放器重播时地址稳定。
  String? localFileUrl(String path) {
    if (path.isEmpty) return null;
    final file = File(path);
    if (!_hasContentSync(file)) return null;
    final token = _hash('localfile:$path');
    _entries[token] = _RemoteEntry(
      url: '',
      cacheId: token,
      contentType: null,
      localOnly: true,
      localPath: path,
    );
    _pruneEntries();
    return '$baseUrl/$_secret/local/$token';
  }

  /// 为文件源来源登记一个本地 HTTP 地址（Range 由代理调用
  /// `FileSource.openRead` 转发）。
  ///
  /// 返回 null 表示文件源不存在或不可用。同一 `cacheKey` 复用同一 token。
  String? fileSourceUrl(
    String cacheKey, {
    required int fileSourceId,
    required String path,
    int startMs = 0,
    int? endMs,
  }) {
    if (path.isEmpty) return null;
    final token = _hash('filesrc:$cacheKey');
    _entries[token] = _RemoteEntry(
      url: '',
      cacheId: token,
      cacheKey: cacheKey,
      fileSourceId: fileSourceId,
      filePath: path,
      startMs: startMs,
      endMs: endMs,
    );
    _pruneEntries();
    return '$baseUrl/$_secret/filesrc/$token';
  }

  /// 为「已完整落盘的音频」登记一个不依赖远端地址的本地地址。
  ///
  /// 远端链接通常几分钟就失效；音频文件却按「曲目+音质」稳定存在磁盘上。
  /// 重播同一首歌时若还要求插件重新取链，既慢又可能失败（这正是
  /// 「播过的歌再播还走兜底」的原因）。命中本地文件时用这个入口，
  /// 完全跳过取链。
  ///
  /// 返回 null 表示本地没有可用缓存（或代理未启动），调用方应正常取链。
  String? localStreamUrl(String cacheKey) {
    final cacheId = _hash('audio:$cacheKey');
    if (!_hasContentSync(_audioFile(cacheId))) return null;
    final token = _hash('local:$cacheKey');
    // 本地命中不需要远端地址与请求头，只在文件真的存在时登记。
    _entries[token] = _RemoteEntry(
      url: '',
      cacheId: cacheId,
      contentType: null,
      localOnly: true,
    );
    _pruneEntries();
    return '$baseUrl/$_secret/local/$token';
  }

  File _audioFile(String cacheId) =>
      File('${_audioDir.path}${Platform.pathSeparator}$cacheId.audio');

  /// 本地命中时判定内容类型：**以缓存文件的实际内容为准**。
  ///
  /// 不记录上游 `Content-Type`：套壳/撒谎的源并不少见（给 FLAC 套 ID3 头却
  /// 报 audio/mpeg），照抄它只会把错误延续下去。文件本身带着格式标识，读它
  /// 才可靠——而且读文件本来就是播放这一步要做的事，顺手读 12 字节即可。
  ///
  /// 嗅探不出来（罕见的私有封装）才退回内存条目或按地址猜。
  Future<String> _localContentType(_RemoteEntry entry) async {
    final sniffed = await _sniffCachedAudioType(entry.cacheId);
    if (sniffed != null) return sniffed;
    return entry.contentType ?? guessAudioType(entry.localPath ?? entry.url);
  }

  /// 读缓存文件的头部判定真实格式；认不出返回 null。
  ///
  /// 支持跳过 ID3v2 标签：服务端常给任意格式套 ID3 头（典型是把 FLAC 当
  /// mp3 分发），真正的格式标识在标签之后，位置由标签长度决定。标签可能
  /// 内嵌几 MB 封面，所以用 seek 而不是整段读进内存。
  Future<String?> _sniffCachedAudioType(String cacheId) async {
    try {
      final file = _audioFile(cacheId);
      if (!await file.exists()) return null;
      return await _sniffAudioFile(file);
    } catch (_) {
      return null;
    }
  }

  /// 嗅探任意音频文件（缓存文件或本地音乐库归档文件）的真实格式。
  Future<String?> _sniffAudioFile(File file) async {
    try {
      if (!await file.exists()) return null;
      final raf = await file.open();
      try {
        final length = await file.length();
        var offset = 0;
        // 最多跳一次 ID3 标签，避免异常数据导致反复 seek。
        for (var attempt = 0; attempt < 2; attempt++) {
          if (offset >= length) return null;
          await raf.setPosition(offset);
          final head = await raf.read(12);
          if (head.isEmpty) return null;
          final result = sniffAudioHead(head);
          if (result.type != null) return result.type;
          final skipTo = result.skipTo;
          if (skipTo == null) return null;
          offset = skipTo;
        }
        return null;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// 同步判断本地音频缓存是否可用（调用方在播放前同步决策）。
  ///
  /// 只做 stat，不读内容：这里要的是「能不能直接播」，几个 KB 的残片
  /// 交给 [_serveAudio] 的 minBytes 判断即可。
  bool _hasContentSync(File file) {
    try {
      return file.existsSync() && file.lengthSync() >= _minAudioBytes;
    } catch (_) {
      return false;
    }
  }

  /// 本地是否已有该曲目的完整音频缓存（播放失败重试时决定要不要清音频）。
  bool hadLocalAudio(String cacheKey) {
    return _hasContentSync(_audioFile(_hash('audio:$cacheKey')));
  }

  /// 登记封面并返回本地地址（同一远端地址复用同一缓存文件）。
  String coverUrl(String remoteUrl) {
    final token = _hash('cover:$remoteUrl');
    _entries[token] = _RemoteEntry(url: remoteUrl, cacheId: token);
    _pruneEntries();
    return '$baseUrl/$_secret/cover/$token';
  }

  /// 清理过期 / 超量的登记条目（Map 按插入顺序，头部即最久未用）。
  void _pruneEntries() {
    if (_entries.isEmpty) return;
    final now = DateTime.now();
    _entries.removeWhere(
      (_, entry) => now.difference(entry.lastUsed) > _entryTtl,
    );
    while (_entries.length > _maxEntries) {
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
      (_, at) => now.difference(at) > _coverFailureTtl * 2,
    );
    _coverTransientFailures.removeWhere(
      (_, at) => now.difference(at) > _coverFailureTtl * 2,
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
    if (_tracks[cacheKey] == null) return;
    // 本地已有完整音频（或链接已缓存）时 open 本来就能秒回，不必再取链。
    if (_hasContentSync(_audioFile(_hash('audio:$cacheKey')))) return;
    if (MediaLinkCache.instance?.get(cacheKey) != null) return;
    try {
      await _resolveRemote(cacheKey);
    } catch (_) {
      // 取链失败：播放器随后自行请求时还会再试一次，这里静默。
    }
  }

  /// 预取封面到磁盘（失败静默）。
  ///
  /// 只处理 http(s)：插件可能返回 `data:` 内联图片或本地路径，无法预取。
  Future<void> prefetchCover(String remoteUrl) async {
    if (!isRemoteHttpUrl(remoteUrl)) return;
    final file = coverFile(_root, _hash('cover:$remoteUrl'));
    if (await hasContent(file)) return;
    // 与 _serveCover 共用并发池：预取和列表请求会同时打向同一批 CDN。
    await _acquireCoverSlot();
    final client = _newHttpClient(timeoutSeconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(remoteUrl));
      applyHeaders(request, null);
      // 建连超时不够：半死的 CDN 连接会让读取永久挂起，这里对关闭与读字节
      // 各加读超时，超时即断开，避免预取协程与句柄长期占用。
      final response = await request.close().timeout(_readTimeout);
      if (response.statusCode != HttpStatus.ok) return;
      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(_readTimeout);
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

  // -------------------------------------------------------------------------
  // 请求处理
  // -------------------------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method != 'GET') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      // 首段必须是随机口令，否则视为未授权访问（用 404 不泄露服务存在）。
      if (segments.length < 3 || segments[0] != _secret) {
        respondNotFound(request);
        return;
      }
      final token = segments[2];
      final entry = _entries[token];
      if (entry == null) {
        // 这条路径原来静默 404，是「冷启动点播放失败」最难定位的一环：
        // 播放器只会报 “Failed to open http://127.0.0.1…”，看不出是代理
        // 没登记、口令不对还是条目被清理。至少把是哪一种记下来。
        AppLogger.instance.warn(
          LogModule.proxy,
          '代理请求的条目不存在，返回 404',
          fields: {
            'kind': segments[1],
            'token': token,
            'entries': '${_entries.length}',
            'knownToken': '${_tokenToKey.containsKey(token)}',
          },
        );
        respondNotFound(request);
        return;
      }
      // 命中即更新最近使用时间，并挪到 Map 末尾（LRU 顺序）。
      entry.lastUsed = DateTime.now();
      _entries.remove(token);
      _entries[token] = entry;
      // 音频请求单独记一条：播放器只会报一句 “Failed to open
      // http://127.0.0.1…”，看不出它到底要了哪一段、代理最慢卡在哪一步。
      // 这条与 _serveAudio 内的分支日志配合，能直接定位是「本地缓存 /
      // 链接缓存 / 现取链」中的哪条、Range 头是什么、总共耗时多久。
      final kind = segments[1];
      final isAudio = kind == 'stream' || kind == 'local' || kind == 'filesrc';
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final watch = Stopwatch()..start();
      if (isAudio) {
        AppLogger.instance.info(
          LogModule.proxy,
          '收到音频请求',
          fields: {
            'kind': kind,
            'range': rangeHeader ?? '无',
            'cacheKey': _keyOf(token) ?? '',
            'localOnly': '${entry.localOnly}',
          },
        );
      }
      try {
        if (kind == 'stream') {
          await _serveAudio(request, entry, cacheKey: _keyOf(token));
        } else if (kind == 'local') {
          // 纯本地命中：远端地址已失效也不影响，直接读磁盘。
          await _serveAudio(request, entry, localOnly: true);
        } else if (kind == 'filesrc') {
          await _serveAudio(request, entry, cacheKey: _keyOf(token));
        } else if (kind == 'cover') {
          await _serveCover(request, entry);
        } else {
          respondNotFound(request);
        }
      } finally {
        if (isAudio) {
          AppLogger.instance.info(
            LogModule.proxy,
            '音频请求处理结束',
            fields: {
              'kind': kind,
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

  /// 处理音频请求：本地文件 → 独立缓存任务（从 `.part` 读 / 等）→ 兜底透传。
  ///
  /// [cacheKey] 非空表示是新式虚拟路径（播放器只知道这一条地址），
  /// 代理需要自己决定用缓存还是向音源取链。
  Future<void> _serveAudio(
    HttpRequest request,
    _RemoteEntry entry, {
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
      if (await hasContent(localFile, minBytes: _minAudioBytes)) {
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
    if (await hasContent(file, minBytes: _minAudioBytes)) {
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

    await task.waitForHeaders();
    // 任务可能已经完成并归档，优先读正式缓存。
    if (await hasContent(file, minBytes: _minAudioBytes)) {
      await _serveCachedFile(request, entry, file, cacheKey);
      return;
    }
    if (task.resolveFailed) {
      _reportProgress(cacheKey, const ResolveFailedProgress());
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
      await task.waitForBytes(start + 1, timeout: _rangeWaitTimeout);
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
    if (await hasContent(file, minBytes: _minAudioBytes)) {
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
      );
    } else {
      respondNotFound(request);
    }
  }

  /// 读文件源（local / webdav / sftp / smb / nfs）并响应（支持 Range）。
  Future<void> _serveFileSource(
    HttpRequest request,
    _RemoteEntry entry,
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

  /// 读本地音乐库归档文件并响应（支持 Range）。
  Future<void> _serveLocalFile(
    HttpRequest request,
    File file,
    String? cacheKey,
  ) async {
    onCacheHit?.call(cacheKey ?? '', MediaCacheHit.file);
    _reportProgress(cacheKey, const CacheFileProgress());
    final contentType =
        await _sniffAudioFile(file) ?? guessAudioType(file.path);
    // 本地归档文件不走缓存副本删除，但统一登记活跃读取，便于后续扩展
    // （例如用户手动删除归档文件时等待读取结束）。用文件路径作键，避免
    // 无 cacheKey 时全部落到同一个 `local:` 键上。
    final readerKey = 'local:${file.path}';
    _enterAudioRead(readerKey);
    try {
      await _serveFile(request, file, contentType: contentType);
    } finally {
      _leaveAudioRead(readerKey);
    }
  }

  /// 读正式缓存文件并响应（含命中日志与进度上报）。
  Future<void> _serveCachedFile(
    HttpRequest request,
    _RemoteEntry entry,
    File file,
    String? cacheKey,
  ) async {
    try {
      _cacheIndex?.touch(
        entry.cacheId,
        sizeBytes: await file.length(),
        kind: 'audio',
      );
    } catch (_) {
      // 索引更新失败不影响读盘。
    }
    onCacheHit?.call(cacheKey ?? '', MediaCacheHit.file);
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
      await _serveFile(request, file, contentType: contentType);
    } finally {
      _leaveAudioRead(entry.cacheId);
    }
  }

  /// 确保某个 cacheId 有独立缓存任务在跑（单飞）。
  _AudioCacheTask _ensureCacheTask(
    String cacheId,
    String? cacheKey,
    _RemoteEntry entry,
  ) {
    final existing = _cacheTasks[cacheId];
    if (existing != null && !existing.isFinalized) return existing;
    final audioFile = _audioFile(cacheId);
    final task = _AudioCacheTask(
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
  Future<ProxiedSource?> _taskSource(_AudioCacheTask task) async {
    var url = task.entry.url;
    var headers = task.entry.headers;
    final cacheKey = task.cacheKey;
    if (cacheKey != null) {
      final cached = MediaLinkCache.instance?.get(cacheKey);
      if (cached != null) {
        url = cached.url;
        headers = cached.headers;
        onCacheHit?.call(cacheKey, MediaCacheHit.link);
        _reportProgress(cacheKey, const CacheLinkProgress());
      }
      if (url.isEmpty) {
        AppLogger.instance.info(
          LogModule.proxy,
          '无链接缓存，开始取链',
          fields: {'cacheKey': cacheKey},
        );
        final resolveWatch = Stopwatch()..start();
        final resolved = await _resolveRemote(cacheKey);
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
          _reportProgress(cacheKey, const ResolveFailedProgress());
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
  Future<void> _runCacheTask(_AudioCacheTask task) async {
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
        final upstreamRequest = await client.getUrl(Uri.parse(url));
        applyHeaders(upstreamRequest, headers);
        final upstreamWatch = Stopwatch()..start();
        final candidate = await upstreamRequest.close();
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
        if (_isLinkExpired(candidate.statusCode)) {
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
            MediaLinkCache.instance?.remove(task.cacheKey!);
            if (attempt == 0) {
              final retried = await _resolveRemote(task.cacheKey);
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
          length >= _minAudioBytes &&
          looksLikeAudio(mime);
      if (!cacheable) {
        await upstream.drain<void>().catchError((_) {});
        task.fallbackUrl = url;
        task.fallbackHeaders = headers;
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
      task.notify();

      var resumeAttempts = 0;
      var current = upstream;
      while (true) {
        try {
          await for (final chunk in current.timeout(_readTimeout)) {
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
        if (resumeAttempts >= _maxResumeRetries) break;

        HttpClientResponse? next;
        var fatal = false;
        while (resumeAttempts < _maxResumeRetries) {
          resumeAttempts++;
          await Future<void>.delayed(_resumeBackoff * resumeAttempts);
          if (task.cancelled) break;
          try {
            final resumeRequest = await client.getUrl(Uri.parse(url));
            applyHeaders(resumeRequest, headers);
            resumeRequest.headers.set(
              HttpHeaders.rangeHeader,
              'bytes=$received-',
            );
            final candidate = await resumeRequest.close().timeout(_readTimeout);
            if (!isAcceptableResumeResponse(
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
      final finished = isDownloadComplete(
        clientGone: false,
        length: length,
        received: received,
      );
      final duration = task.cacheKey == null
          ? null
          : _tracks[task.cacheKey!]?.item.duration;
      final suspectedTrial =
          finished &&
          looksLikeShortTrial(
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
            _cacheIndex?.touch(
              task.cacheId,
              sizeBytes: await task.audioFile.length(),
              kind: 'audio',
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

  /// 整段请求：从缓存任务的 `.part` 边下边读给播放器。
  ///
  /// 任务在后台继续下载；播放器断开只是停止本次读取并释放读租约，
  /// 不会取消任务。
  Future<void> _streamTaskToResponse(
    HttpRequest request,
    _AudioCacheTask task,
    _RemoteEntry entry,
    File file,
    String? cacheKey,
    String contentType,
    int total,
    String? rawRange,
  ) async {
    if (!task.acquireReader()) {
      await task.finalized;
      if (await hasContent(file, minBytes: _minAudioBytes)) {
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
    _AudioCacheTask task,
    File file,
    _RemoteEntry entry,
    String? cacheKey,
    String? rawRange,
  ) async {
    await task.archiveDone;
    if (await hasContent(file, minBytes: _minAudioBytes)) {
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
    _AudioCacheTask task,
    File file,
    int start,
    int end,
    int total,
    String contentType,
    String? cacheKey,
    _RemoteEntry entry,
    String? rawRange,
  ) async {
    if (!task.acquireReader()) {
      await task.finalized;
      if (await hasContent(file, minBytes: _minAudioBytes)) {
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
                .timeout(_readTimeout);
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
    String? rawRange,
  ) async {
    final client = _newHttpClient();
    try {
      final upstreamRequest = await client.getUrl(Uri.parse(url));
      applyHeaders(upstreamRequest, headers);
      final raw = rawRange?.trim();
      if (raw != null && raw.isNotEmpty && raw != 'bytes=0-') {
        upstreamRequest.headers.set(HttpHeaders.rangeHeader, raw);
      }
      final upstream = await upstreamRequest.close();
      if (_isLinkExpired(upstream.statusCode)) {
        await upstream.drain<void>().catchError((_) {});
        respondNotFound(request);
        return;
      }
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        upstream.headers.contentType?.toString() ?? guessAudioType(url),
      );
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
        await for (final chunk in upstream.timeout(_readTimeout)) {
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

  /// 通过上层注入的解析器取链；返回 null 表示彻底失败。
  Future<ProxiedSource?> _resolveRemote(String? cacheKey) async {
    if (cacheKey == null) return null;
    // 单飞：播放前预解析与播放器自身的请求可能同时到达，同一个 key 只向
    // 音源要一次链，避免插件被并发调用、兜底链被重复走一遍。
    final running = _resolving[cacheKey];
    if (running != null) return running;
    final future = _doResolveRemote(cacheKey);
    _resolving[cacheKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_resolving[cacheKey], future)) _resolving.remove(cacheKey);
    }
  }

  /// 同一缓存键正在进行的取链。
  final Map<String, Future<ProxiedSource?>> _resolving = {};

  /// 正在运行的独立缓存任务（按 cacheId 单飞）。
  final Map<String, _AudioCacheTask> _cacheTasks = {};

  /// 非零 Range 等待缓存追上目标位置的最长时间；超时则回退为上游透传。
  ///
  /// m4a/mp4 的 moov 在文件尾，播放器常对尾部发 Range；如果缓存慢，
  /// 不能把请求无限挂住，超时直接让上游回该区间（不写盘）。
  static const Duration _rangeWaitTimeout = Duration(seconds: 5);

  Future<ProxiedSource?> _doResolveRemote(String cacheKey) async {
    final track = _tracks[cacheKey];
    final resolver = trackResolver;
    if (track == null || resolver == null) return null;
    try {
      final source = await resolver(
        track.item,
        track.quality,
        onProgress: (progress) => onResolveProgress?.call(cacheKey, progress),
      );
      if (source == null) {
        _noteResolveFailure(cacheKey, track);
        return null;
      }
      if (source.cacheable) {
        MediaLinkCache.instance?.put(cacheKey, source.url, source.headers);
      }
      // 这里不重置连续失败计数：取链成功不等于这首放出来了（open 仍可能
      // 失败）。「真的播出来了」只有播放器知道，由 [notePlaybackSucceeded]
      // 上报后才清零——否则每首取链成功都会把计数抹掉，永远攒不到上限。
      return source;
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '代理取链失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      _noteResolveFailure(cacheKey, track);
      return null;
    }
  }

  /// 记一次取链失败。
  ///
  /// 只有「顺序播放自动切歌」才计入连续失败：用户手动点播失败是他自己的
  /// 操作结果，不该把整条队列停掉。同一首的多次取链（预解析、播放器请求、
  /// 链接过期重取）由 [ResolveFailureCounter] 去重，一首只算一次。
  void _noteResolveFailure(String cacheKey, _TrackRef track) {
    if (!track.auto) return;
    _countFailure(cacheKey);
  }

  /// 播放器上报「这首确定播不了」（取链通了但 open 失败）。
  ///
  /// 取链次数归代理，可「这一首到底放没放出来」只有播放器知道，所以由它
  /// 上报事实、代理负责计数与阈值——两边都不越界。
  ///
  /// [auto] 由调用方给出：直连回退路径的曲目可能根本没经过 [registerTrack]，
  /// 反查不到登记信息，不能指望它。
  void notePlaybackFailed(String cacheKey, {required bool auto}) {
    if (!auto) return;
    _countFailure(cacheKey);
  }

  /// 播放器上报「这首真的播出来了」：自动连播恢复正常，连续计数清零。
  ///
  /// 不在 [notePlaybackFailed] 的反面自动处理：取链成功、open 成功都不等于
  /// 用户真的听到了声音（可能排在缓存后面就失败了）。归零条件越保守，越不
  /// 容易出现「一直失败却永远攒不到上限」。
  void notePlaybackSucceeded(String cacheKey, {required bool auto}) {
    if (!auto) return;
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

  /// 取链进度回调（UI 用它显示「正在取链 / 兜底」文案）。
  void Function(String cacheKey, MediaResolveProgress progress)?
  onResolveProgress;

  /// 上报一次进度；[cacheKey] 为空（老式直连路径）时不上报。
  void _reportProgress(String? cacheKey, MediaResolveProgress progress) {
    if (cacheKey == null || cacheKey.isEmpty) return;
    onResolveProgress?.call(cacheKey, progress);
  }

  /// 同一请求内的断流续传最大重试次数。
  static const int _maxResumeRetries = 3;

  /// 续传前的退避基数（400ms × 第几次）。
  static const Duration _resumeBackoff = Duration(milliseconds: 400);

  /// 疑似试听片段：声明时长 ≥ 2 分钟却不足 520KB。
  static const int _trialMinDurationSeconds = 120;
  static const int _trialMaxBytes = 520 * 1024;

  /// 本次收到的内容是否像「试听片段 / 截断流」，不应进入持久缓存。
  ///
  /// 上游正常返回 200 但只给 30 秒试听时 `received == length`，单看
  /// [isDownloadComplete] 会把它当完整文件归档，下次播放直接命中残片。
  /// 这里补一层基于「声明时长 + 体积」的启发式判定：时长 ≥ 2 分钟却不足
  /// 520KB，几乎可以确定是试听片段。
  @visibleForTesting
  static bool looksLikeShortTrial({
    required int received,
    Duration? duration,
    int? expectedLength,
  }) {
    if (received <= 0) return false;
    if (expectedLength != null &&
        expectedLength > 0 &&
        received + 4096 < expectedLength) {
      return true;
    }
    if (duration != null &&
        duration.inSeconds >= _trialMinDurationSeconds &&
        received < _trialMaxBytes) {
      return true;
    }
    return false;
  }

  /// 续传响应是否可接受：必须是 206，且 Content-Range 起点等于已收字节数。
  @visibleForTesting
  static bool isAcceptableResumeResponse({
    required int statusCode,
    required String? contentRange,
    required int expectedStart,
  }) {
    if (statusCode != HttpStatus.partialContent) return false;
    if (contentRange == null) return false;
    final match = RegExp(r'bytes\s+(\d+)-').firstMatch(contentRange);
    if (match == null) return false;
    return int.tryParse(match.group(1)!) == expectedStart;
  }

  /// 这次上游拉取是否真的收全了，可以归档成正式缓存。
  ///
  /// 两条硬条件，缺一不可：
  /// - **客户端没断开**（断开说明只播了一部分，残片不归档）；
  /// - **本次确实收到了全部字节**（`received >= length`）。长度未知（`length < 0`，
  ///   如 chunked）时只能信 `received` 拿到过内容。
  ///
  /// 曾经这里还有一条 `resumable` 旁路，把「残片 + 本次能拼成完整文件」当成
  /// 已完成，结果上游在响应头之后提前断开时，半截残片被 rename 成正式缓存，
  /// 之后每次播放都读这个坏文件。现在只允许同一请求内的 Range 续传，
  /// 跨请求的旧残片仍然一律丢弃。
  @visibleForTesting
  static bool isDownloadComplete({
    required bool clientGone,
    required int length,
    required int received,
  }) {
    if (clientGone) return false;
    if (length < 0) return received > 0;
    return received >= length;
  }

  /// 这些状态码通常意味着「URL 签名失效」，需要重新向音源取链。
  static bool _isLinkExpired(int statusCode) =>
      statusCode == HttpStatus.unauthorized ||
      statusCode == HttpStatus.forbidden ||
      statusCode == HttpStatus.notFound ||
      statusCode == HttpStatus.gone;

  Future<void> _serveCover(HttpRequest request, _RemoteEntry entry) async {
    final file = coverFile(_root, entry.cacheId);
    if (await hasContent(file, minBytes: _minCoverBytes)) {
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
          DateTime.now().difference(transientAt) >= _coverTransientTtl;
      final hardExpired =
          DateTime.now().difference(failedAt) >= _coverFailureTtl;
      // 没有瞬时标记时，必须等长 TTL 结束才重试。
      final blocked = transientAt == null ? !hardExpired : !transientExpired;
      if (blocked) {
        respondNotFound(request);
        return;
      }
    }

    final client = _newHttpClient();
    await _acquireCoverSlot();
    try {
      final upstreamRequest = await client.getUrl(Uri.parse(entry.url));
      applyHeaders(upstreamRequest, entry.headers);
      final upstream = await upstreamRequest.close();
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
          .timeout(_readTimeout)
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
      final contentType = upstream.headers.contentType?.mimeType ?? '';
      // 只缓存「看着像图片且不太小」的响应，防止把错误页写成封面。
      if (bytes.length >= _minCoverBytes && contentType.startsWith('image/')) {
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
      if (bytes.length >= _minCoverBytes) {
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

  /// 封面下载失败的记录（cacheId → 失败时间）。
  final Map<String, DateTime> _coverFailures = {};

  /// 其中属于「瞬时网络问题」的那部分。
  ///
  /// 与 [_coverFailures] 并存：命中这个 map 的地址用更短的冷却时间，
  /// 让弱网恢复后封面能尽快重试，而不是干等 10 分钟。
  final Map<String, DateTime> _coverTransientFailures = {};

  /// 失败后多久允许重试（内容不可用 / 证书错误这类长期问题）。
  static const Duration _coverFailureTtl = Duration(minutes: 10);

  /// 瞬时失败（DNS/建连/超时）的重试间隔。
  static const Duration _coverTransientTtl = Duration(seconds: 20);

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

  /// 取 URL 的主机名，失败时原样返回，日志里至少要能看出打到哪个域。
  String _hostOf(String url) {
    final uri = Uri.tryParse(url);
    return uri?.host.isNotEmpty == true ? uri!.host : url;
  }

  /// URL 太长会把日志行撑得很宽，截断保留能定位的部分。
  String _short(String url, {int max = 120}) =>
      url.length <= max ? url : '${url.substring(0, max)}…';

  /// 把异常归类成一句可读的原因，便于在日志里快速判断方向。
  String _describeError(Object error) {
    final text = error.toString();
    if (text.contains('CERTIFICATE_VERIFY_FAILED') ||
        text.contains('HandshakeException')) {
      return 'TLS证书校验失败';
    }
    if (error is TimeoutException) return '读取超时';
    if (error is SocketException) return '连接失败';
    if (text.contains('HttpException')) return 'HTTP协议错误';
    if (error is FormatException) return '地址格式错误';
    return error.runtimeType.toString();
  }

  /// 从磁盘文件响应，支持 Range 断点。
  Future<void> _serveFile(
    HttpRequest request,
    File file, {
    required String contentType,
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
    // 每个响应后立即断开连接：播放器会并发大量 Range 请求，
    // keep-alive 连接在 iOS 上会累积到耗尽文件句柄。
    response.headers.set(HttpHeaders.connectionHeader, 'close');
    if (range == null) {
      response.statusCode = HttpStatus.ok;
      response.headers.contentLength = total;
      await response.addStream(file.openRead());
    } else {
      final (start, end) = range;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
      response.headers.contentLength = end - start + 1;
      await response.addStream(file.openRead(start, end + 1));
    }
    // 先把数据真正写进 socket 再 close：大文件走本地缓存时，客户端可能
    // 还没读完内核缓冲就遇到 close，表现为 `Connection closed while
    // receiving data`。flush 后 close 能避免这类截断。
    await response.flush();
    await response.close();
  }

  String _hash(String input) => md5.convert(utf8.encode(input)).toString();
}
