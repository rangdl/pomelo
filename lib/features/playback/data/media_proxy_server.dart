import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';

// 链接缓存已拆到独立文件，这里重新导出：调用方无需同时改 import。
import 'media_link_cache.dart';
import 'media_cache_index.dart';
export 'media_link_cache.dart';
import 'media_proxy_http_utils.dart';
import 'resolve_failure_counter.dart';
import '../../../shared/media/media_contract.dart';
import '../../../shared/models/track.dart';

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
    return entry.contentType ?? guessAudioType(entry.url);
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
    final file = File(
      '${_audioDir.path}${Platform.pathSeparator}${_hash('audio:$cacheKey')}'
      '.audio',
    );
    try {
      if (await file.exists()) await file.delete();
      // 残片一并清掉：否则下次播放会拿这个坏残片当续传起点。
      final part = File('${file.path}.downloading');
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
      final isAudio = kind == 'stream' || kind == 'local';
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

  /// 请求是否要整段文件（没有 Range，或 Range 从 0 开始）。
  bool _isWholeFileRequest(HttpRequest request) {
    final raw = request.headers.value(HttpHeaders.rangeHeader)?.trim();
    if (raw == null || raw.isEmpty) return true;
    return raw == 'bytes=0-';
  }

  /// 等另一路请求把同一首下完（最多 [timeout]）。
  ///
  /// 返回 true 表示缓存已就绪、调用方可以直接读盘；false 表示没人下载或
  /// 下载失败，调用方照常走自己的下载流程。
  ///
  /// 为什么需要：播放器切歌/重播时会并发发多条 `bytes=0-`，若每条都自己去
  /// 拉一遍，既浪费流量，多路同时写盘还会互相踩（曾导致 rename 失败、
  /// 缓存永远建不起来）。
  Future<bool> _waitForInflightDownload(
    String cacheKey,
    String cacheId, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!_writingParts.contains(cacheId)) return false;
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // 下载结束（成功归档或失败放弃）就不再等。
      if (!_writingParts.contains(cacheId)) {
        return _hasContentSync(_audioFile(cacheId));
      }
    }
    return _hasContentSync(_audioFile(cacheId));
  }

  /// 处理音频请求：本地文件 → 链接缓存 → 取链/兜底，全部在这一层完成。
  ///
  /// [cacheKey] 非空表示是新式虚拟路径（播放器只知道这一条地址），
  /// 代理需要自己决定用缓存还是向音源取链。
  Future<void> _serveAudio(
    HttpRequest request,
    _RemoteEntry entry, {
    bool localOnly = false,
    String? cacheKey,
  }) async {
    final file = _audioFile(entry.cacheId);
    // 1) 已完整落盘的音频：直接读盘，不碰网络也不取链。
    if (await hasContent(file, minBytes: _minAudioBytes)) {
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
      // 类型以磁盘边车为准：缓存里可能是 FLAC，按 MP3 报给播放器会解码失败。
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
      return;
    }

    // 1.5) 另一个请求正在下载同一首：从头拉的请求直接等它写完再读缓存，
    // 不要重复下载。播放器切歌/重播会并发发多条 `bytes=0-`，重复下载既浪费
    // 流量，两路同时写盘还会互相踩。
    //
    // 只对「从头整段拉」生效：带非零 Range 的请求（拖动、读尾部元数据）
    // 没法用一份还没写完的文件，必须直接透传。
    if (cacheKey != null && _isWholeFileRequest(request)) {
      if (await _waitForInflightDownload(cacheKey, entry.cacheId)) {
        if (await hasContent(file, minBytes: _minAudioBytes)) {
          try {
            _cacheIndex?.touch(
              entry.cacheId,
              sizeBytes: await file.length(),
              kind: 'audio',
            );
          } catch (_) {
            // 索引更新失败不影响读盘。
          }
          onCacheHit?.call(cacheKey, MediaCacheHit.file);
          _reportProgress(cacheKey, const CacheFileProgress());
          final contentType = await _localContentType(entry);
          AppLogger.instance.info(
            LogModule.proxy,
            '等待中的下载完成，改用本地缓存',
            fields: {'cacheKey': cacheKey, 'bytes': '${await file.length()}'},
          );
          await _serveFile(request, file, contentType: contentType);
          return;
        }
      }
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

    // 2) 有播放链接缓存就直接用（不过期，失效由上游状态码判定）。
    var remoteUrl = entry.url;
    var headers = entry.headers;
    final cached = cacheKey == null
        ? null
        : MediaLinkCache.instance?.get(cacheKey);
    if (cached != null) {
      remoteUrl = cached.url;
      headers = cached.headers;
      if (cacheKey != null) {
        onCacheHit?.call(cacheKey, MediaCacheHit.link);
        _reportProgress(cacheKey, const CacheLinkProgress());
      }
    }

    // 3) 没有缓存链接：向音源取链（含兜底）。
    if (remoteUrl.isEmpty) {
      AppLogger.instance.info(
        LogModule.proxy,
        '无链接缓存，开始取链',
        fields: {'cacheKey': cacheKey ?? ''},
      );
      final resolveWatch = Stopwatch()..start();
      final resolved = await _resolveRemote(cacheKey);
      AppLogger.instance.info(
        LogModule.proxy,
        resolved == null ? '取链失败' : '取链完成',
        fields: {
          'cacheKey': cacheKey ?? '',
          'elapsedMs': '${resolveWatch.elapsedMilliseconds}',
          if (resolved != null) 'host': hostOf(resolved.url),
        },
      );
      if (resolved == null) {
        _reportProgress(cacheKey, const ResolveFailedProgress());
        respondNotFound(request);
        return;
      }
      remoteUrl = resolved.url;
      headers = resolved.headers;
    }

    var resolvedEntry = _RemoteEntry(
      url: remoteUrl,
      cacheId: entry.cacheId,
      headers: headers,
      // cacheKey 必须带上：_proxyAudio 靠它上报链接过期进度并回调
      // onLinkExpired。漏传时 entry.cacheKey 恒为 null，两件事都不会发生。
      cacheKey: cacheKey,
    );
    final expired = await _proxyAudio(request, resolvedEntry, file);
    // 链接过期：就地淘汰缓存并重新取链（可能走兜底），对播放器透明。
    if (expired && cacheKey != null) {
      MediaLinkCache.instance?.remove(cacheKey);
      final retried = await _resolveRemote(cacheKey);
      if (retried == null) {
        respondNotFound(request);
        return;
      }
      resolvedEntry = _RemoteEntry(
        url: retried.url,
        cacheId: entry.cacheId,
        headers: retried.headers,
        cacheKey: cacheKey,
      );
      // 第二次仍过期就不再重试（避免死循环），直接让播放器拿到 404，
      // 否则这条响应永远不会被关闭，iOS 上会不断泄漏文件句柄。
      final expiredAgain = await _proxyAudio(request, resolvedEntry, file);
      if (expiredAgain) {
        MediaLinkCache.instance?.remove(cacheKey);
        respondNotFound(request);
      }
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

  /// 正在写盘中的缓存文件（按 cacheId 独占）。
  ///
  /// 播放器 open 时常并发送多条请求（探测 + 拉流），若都去写同一个
  /// `.downloading` 残片，内容会互相覆盖/交错，rename 后就是坏文件。
  /// 这里只允许一个请求落盘，其余照常透传给客户端但不写盘。
  final Set<String> _writingParts = {};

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

  /// 把远端音频边转发给播放器边写盘。
  ///
  /// 缓存文件只认 `<cacheId>.audio`：下载过程写进**每次请求独有的**临时文件
  /// （`<cacheId>.audio.downloading.<时间戳>.tmp`），确认收满后才原子改名为
  /// 正式文件。因此半截内容永远不会被当成可播资源。
  ///
  /// 临时文件为什么必须每次唯一：播放器会并发发多条请求（`bytes=0-` 整段拉，
  /// 外加若干条尾部 Range 找 FLAC 元数据）。早先所有请求共用一个
  /// `.downloading`，区间请求清理时会把正在写的那份删掉，对方收尾 rename
  /// 就报 `PathNotFoundException`，缓存永远建不起来。
  ///
  /// **只允许同一请求内续传，不允许跨请求复用旧残片**：请求开始时仍从头写，
  /// 旧的 `.part` 会被覆盖；只有本次请求的流中途断开（超时 / 提前 EOF）时，
  /// 才用已收字节数作为 `Range: bytes=<received>-` 起点重连，最多 3 次。
  /// 这样既能让弱网下的长曲少断一次，又不会把上次残留的残片拼进来——后者
  /// 能通过大小检查、能通过格式嗅探，却播两秒就 `Error decoding audio`。
  Future<bool> _proxyAudio(
    HttpRequest request,
    _RemoteEntry entry,
    File cacheFile,
  ) async {
    final client = _newHttpClient();
    IOSink? sink;
    // 下载中的临时文件。只有一个，同一时刻只有一个请求写它
    // （由 _writingParts 保证），其余请求只透传不落盘。
    final part = File('${cacheFile.path}.part');
    try {
      final rawRange = request.headers.value(HttpHeaders.rangeHeader)?.trim();
      // `bytes=0-` 就是「从头整段拉」：不转发 Range，让上游返回 200 全量，
      // 这样首次播放也能边播边存；真正的拖动（带具体区间）才原样透传。
      final fullFromStart = rawRange == null || rawRange == 'bytes=0-';

      HttpClientResponse upstream;
      while (true) {
        final upstreamRequest = await client.getUrl(Uri.parse(entry.url));
        applyHeaders(upstreamRequest, entry.headers);
        if (!fullFromStart) {
          upstreamRequest.headers.set(HttpHeaders.rangeHeader, rawRange);
        }
        final upstreamWatch = Stopwatch()..start();
        upstream = await upstreamRequest.close();
        // 代理在这里才第一次拿到上游响应——冷启动时上游还要做 TLS 握手，
        // 这段耗时决定了播放器等多久才看到响应头。之前完全没有这条记录，
        // 只能靠「猜」判断是不是卡在这里。
        AppLogger.instance.info(
          LogModule.proxy,
          '上游已响应',
          fields: {
            'status': '${upstream.statusCode}',
            'host': hostOf(entry.url),
            'contentLength': '${upstream.contentLength}',
            'mime': upstream.headers.contentType?.mimeType ?? '',
            'upstreamMs': '${upstreamWatch.elapsedMilliseconds}',
          },
        );

        // 链接过期（签名失效）时上游不会给内容：交给调用方重取链接。
        if (_isLinkExpired(upstream.statusCode)) {
          await upstream.drain<void>();
          AppLogger.instance.warn(
            LogModule.proxy,
            '播放链接已过期，准备重新取链',
            fields: {'status': '${upstream.statusCode}'},
          );
          onLinkExpired?.call(entry.cacheKey, entry.cacheId);
          if (entry.cacheKey != null) {
            onResolveProgress?.call(
              entry.cacheKey!,
              const LinkExpiredProgress(),
            );
          }
          // 此时还没开始写盘（临时文件在上游响应成功后才创建），无需清理。
          // 上游连接必须彻底释放：iOS 上泄漏会迅速耗尽文件句柄。
          client.close(force: true);
          // 不关闭客户端响应：交给调用方重新取链后再写。
          return true;
        }
        break;
      }

      final response = request.response;
      final length = upstream.contentLength;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      // 同上：转发流也强制短连接，避免并发 Range 请求堆积句柄。
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      final contentTypeHeader =
          upstream.headers.contentType?.toString() ?? guessAudioType(entry.url);
      response.headers.set(HttpHeaders.contentTypeHeader, contentTypeHeader);

      response.statusCode = upstream.statusCode;
      final contentRange = upstream.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      if (contentRange != null) {
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
      }
      if (length >= 0) response.headers.contentLength = length;

      // 只有「完整 200、长度已知且看起来确实是音频」才落盘；
      // 拖动产生的区间请求、错误页（text/html 等）一律只透传不缓存。
      final mime = upstream.headers.contentType?.mimeType ?? '';
      // 同一 cacheId 已有请求在写盘时，本次不写（避免并发写坏同一残片）。
      final canWrite = _writingParts.add(entry.cacheId);
      final cacheable =
          canWrite &&
          fullFromStart &&
          upstream.statusCode == HttpStatus.ok &&
          length >= _minAudioBytes &&
          looksLikeAudio(mime);
      // 只有完整 200 且长度已知的下载才允许在同一请求内续传；拖动请求
      // （206 透传）不落盘也不续传。
      final resumable = cacheable && length > 0;
      if (cacheable) {
        await cacheFile.parent.create(recursive: true);
        // 从头写。此时已持有写盘独占，不会有第二个请求同时写这个文件。
        sink = part.openWrite(mode: FileMode.write);
      } else if (canWrite) {
        // 本次没落盘（不是完整 200 / 非音频），释放独占，别挡住别人。
        _writingParts.remove(entry.cacheId);
      }

      // 客户端中途断开（拖动、切歌）时，尽快停止拉取上游。
      var clientGone = false;
      unawaited(
        response.done.catchError((Object _) {
          clientGone = true;
        }),
      );
      var received = 0;
      var resumeAttempts = 0;
      var current = upstream;

      while (true) {
        try {
          await for (final chunk in current.timeout(_readTimeout)) {
            if (clientGone) break;
            received += chunk.length;
            response.add(chunk);
            sink?.add(chunk);
          }
        } catch (e) {
          AppLogger.instance.debug(
            LogModule.proxy,
            '上游音频流中断',
            fields: {
              'cacheKey': entry.cacheKey ?? '',
              'received': '$received',
              'expected': '$length',
              'kind': describeError(e),
            },
          );
        }
        if (clientGone) break;
        if (received >= length) break;
        if (!resumable || resumeAttempts >= _maxResumeRetries) break;

        // 同一请求内续传：以已收字节数为 Range 起点重连，最多 3 次。
        HttpClientResponse? next;
        var fatal = false;
        while (resumeAttempts < _maxResumeRetries) {
          resumeAttempts++;
          await Future<void>.delayed(_resumeBackoff * resumeAttempts);
          if (clientGone) break;
          try {
            final resumeRequest = await client.getUrl(Uri.parse(entry.url));
            applyHeaders(resumeRequest, entry.headers);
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
                  'cacheKey': entry.cacheKey ?? '',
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
                'cacheKey': entry.cacheKey ?? '',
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
            'cacheKey': entry.cacheKey ?? '',
            'resumeFrom': '$received',
            'attempt': '$resumeAttempts',
            'expected': '$length',
          },
        );
      }

      await sink?.flush();
      await sink?.close();
      sink = null;
      // 无论客户端是否断开都尝试收尾：半断（TCP 未 FIN）时若跳过 close，
      // 这条响应会挂在 idleTimeout 之外迟迟不释放。
      try {
        await response.close();
      } catch (_) {
        // 客户端已断开时 close 可能抛，忽略。
      }

      if (cacheable) {
        // 只有「客户端没断开 + 真的收满声明长度」才归档。
        // 其余情况（切歌、拖动、上游提前断开）一律丢弃临时文件——
        // 半截内容留在磁盘上只会变成下次播放的坏缓存。
        final finished = isDownloadComplete(
          clientGone: clientGone,
          length: length,
          received: received,
        );
        final duration = entry.cacheKey == null
            ? null
            : _tracks[entry.cacheKey]?.item.duration;
        final suspectedTrial =
            finished &&
            looksLikeShortTrial(
              received: received,
              duration: duration,
              expectedLength: length,
            );
        if (finished && !suspectedTrial) {
          try {
            // 先写临时名再原子改名：中途失败不会破坏已有的好缓存。
            await part.rename(cacheFile.path);
            // 记下真实 MIME，供本次进程内的透传响应使用。
            // 不做持久化：本地命中时一律按文件内容嗅探，上游说什么不算数。
            entry.contentType = upstream.headers.contentType?.toString();
            try {
              _cacheIndex?.touch(
                entry.cacheId,
                sizeBytes: await cacheFile.length(),
                kind: 'audio',
              );
            } catch (_) {
              // 索引更新失败不影响播放。
            }
            unawaited(enforceLimit());
          } catch (e) {
            AppLogger.instance.warn(
              LogModule.storage,
              '归档音频缓存失败',
              fields: {'kind': describeError(e)},
              exception: e,
            );
          }
        } else {
          // 没下完，或看起来是试听片段：立即删，绝不留到下次。
          try {
            if (await part.exists()) await part.delete();
          } catch (_) {
            // 忽略。
          }
          AppLogger.instance.debug(
            LogModule.proxy,
            suspectedTrial ? '疑似试听片段，不写入持久缓存' : '下载未完成，丢弃临时缓存',
            fields: {
              'cacheKey': entry.cacheKey ?? '',
              'received': '$received',
              'expected': '$length',
              'clientGone': '$clientGone',
              'suspectedTrial': '$suspectedTrial',
            },
          );
        }
      }
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '代理音频失败',
        fields: {
          'host': hostOf(entry.url.isEmpty ? '' : entry.url),
          'kind': describeError(e),
        },
        exception: e,
      );
      try {
        await sink?.close();
      } catch (_) {
        // 忽略。
      }
      // 异常退出：临时文件同样不能留。
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {
        // 忽略。
      }
      try {
        await request.response.close();
      } catch (_) {
        // 忽略。
      }
    } finally {
      // 释放写盘独占（无论成功/失败/客户端断开）。
      _writingParts.remove(entry.cacheId);
      client.close(force: true);
    }
    return false;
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
