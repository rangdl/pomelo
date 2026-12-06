import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';

/// 是否为可直接下载的远端 http(s) 地址。
///
/// 插件有时把封面写成 `data:image/svg+xml;base64,…`（占位图）或本地路径，
/// 这类地址既不能交给代理下载，也不能交给 `Image.network`，需调用方单独处理。
bool isRemoteHttpUrl(String url) =>
    url.startsWith('http://') || url.startsWith('https://');

/// 把远端封面地址换成「本地代理地址」。
///
/// 本地服务会下载并落盘缓存，避免每次列表滚动都重新请求远端；
/// 非 http(s) 地址与本地服务未启动时（如单测）原样返回。
String cachedArtworkUrl(String url) {
  if (!isRemoteHttpUrl(url)) return url;
  return MediaProxyServer.instance?.coverUrl(url) ?? url;
}

/// 媒体缓存占用（字节）。
class MediaCacheUsage {
  const MediaCacheUsage({required this.audioBytes, required this.coverBytes});

  static const empty = MediaCacheUsage(audioBytes: 0, coverBytes: 0);

  final int audioBytes;
  final int coverBytes;

  int get total => audioBytes + coverBytes;
}

/// 一条已解析出的远端播放地址（带防盗链请求头）。
class CachedMediaLink {
  const CachedMediaLink({
    required this.url,
    this.headers,
    required this.savedAt,
  });

  final String url;
  final Map<String, String>? headers;
  final DateTime savedAt;
}

/// 播放链接缓存（内存 + 磁盘）。
///
/// **不设过期时间**：音源返回的地址虽然带签名会失效，但本地代理每次播放都会
/// 真正去请求一次；请求失败（401/403/404/410 或超时）才判定「链接过期」并
/// 重新取链。这样正常重播完全不碰音源接口，失效时也能立刻发现而不是干等 TTL。
class MediaLinkCache {
  MediaLinkCache._(this._file);

  /// 由 main() 启动时注入；未初始化时为 null（单测/纯逻辑场景）。
  static MediaLinkCache? instance;

  static const String _fileName = 'media_links.json';

  final File _file;
  final Map<String, CachedMediaLink> _items = {};
  Timer? _writeTimer;
  bool _dirty = false;

  static Future<MediaLinkCache> open() async {
    final dir = await getApplicationSupportDirectory();
    final cache = MediaLinkCache._(
      File('${dir.path}${Platform.pathSeparator}$_fileName'),
    );
    await cache._load();
    return cache;
  }

  Future<void> _load() async {
    try {
      if (!await _file.exists()) return;
      final data = jsonDecode(await _file.readAsString());
      if (data is! Map) return;
      data.forEach((key, value) {
        if (value is! Map) return;
        final url = value['url'];
        if (url is! String || url.isEmpty) return;
        final headers = value['headers'];
        _items['$key'] = CachedMediaLink(
          url: url,
          headers: headers is Map
              ? {for (final e in headers.entries) '${e.key}': '${e.value}'}
              : null,
          savedAt:
              DateTime.tryParse('${value['savedAt'] ?? ''}') ?? DateTime.now(),
        );
      });
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '读取播放链接缓存失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  CachedMediaLink? get(String key) => _items[key];

  void put(String key, String url, Map<String, String>? headers) {
    _items[key] = CachedMediaLink(
      url: url,
      headers: headers,
      savedAt: DateTime.now(),
    );
    _dirty = true;
    _writeTimer?.cancel();
    _writeTimer = Timer(const Duration(seconds: 2), _flush);
  }

  int get count => _items.length;

  /// 淘汰单条链接（播放失败时调用，避免反复命中同一个失效地址）。
  void remove(String key) {
    if (_items.remove(key) == null) return;
    _dirty = true;
    _writeTimer?.cancel();
    _writeTimer = Timer(const Duration(seconds: 2), _flush);
  }

  /// 清空链接缓存（内存 + 磁盘）。
  Future<void> clear() async {
    _items.clear();
    _dirty = false;
    _writeTimer?.cancel();
    try {
      if (await _file.exists()) await _file.delete();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '清除播放链接缓存失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 立即落盘（进程退出/退后台前调用，避免 2s 防抖窗口内的最后一次变更丢失）。
  Future<void> flushNow() {
    _writeTimer?.cancel();
    _writeTimer = null;
    return _flush();
  }

  Future<void> _flush() async {
    if (!_dirty) return;
    _dirty = false;
    try {
      final payload = <String, dynamic>{
        for (final entry in _items.entries)
          entry.key: {
            'url': entry.value.url,
            if (entry.value.headers != null) 'headers': entry.value.headers,
            'savedAt': entry.value.savedAt.toIso8601String(),
          },
      };
      await _file.writeAsString(jsonEncode(payload));
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '保存播放链接缓存失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }
}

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
  const _TrackRef({required this.item, required this.quality});

  final Track item;
  final String quality;
}

/// 一次取链结果（代理只关心「能播的地址 + 必要的请求头」）。
class ProxiedSource {
  const ProxiedSource(this.url, [this.headers, this.cacheable = true]);

  final String url;
  final Map<String, String>? headers;

  /// 是否允许写入宿主链接缓存：插件声明 `cacheControl: "no-store"` 时为 false。
  final bool cacheable;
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
sealed class MediaResolveProgress {
  const MediaResolveProgress();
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
  Future<MediaCacheUsage> usage() async {
    return MediaCacheUsage(
      audioBytes: await _dirSize(_audioDir),
      coverBytes: await _dirSize(_coverDir),
    );
  }

  Future<void> clearAudioCache() => _clearDir(_audioDir);

  Future<void> clearCoverCache() => _clearDir(_coverDir);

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
      final infos = <({File file, int length, DateTime modified})>[];
      var total = 0;
      final now = DateTime.now();
      for (final dir in [_audioDir, _coverDir]) {
        if (!await dir.exists()) continue;
        await for (final entity in dir.list(recursive: true)) {
          if (entity is! File) continue;
          final isPart = entity.path.endsWith('.downloading');
          try {
            final length = await entity.length();
            final modified = await entity.lastModified();
            // 残片也要计入总量：频繁切歌/拖动会留下大量残片，
            // 不计入的话用户设的缓存上限形同虚设。
            if (isPart) {
              // 但过旧的残片直接删掉（续传价值已经没有了）。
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
      final target = (maxCacheBytes * 0.9).round();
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
  String registerTrack(
    String cacheKey, {
    required Track item,
    required String quality,
  }) {
    _tracks[cacheKey] = _TrackRef(item: item, quality: quality);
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
  /// 播放前先等这次取链完成，open 时链接已在缓存里，代理可以立即响应。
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
    final file = _coverFile(_hash('cover:$remoteUrl'));
    if (await _hasContent(file)) return;
    final client = _newHttpClient(timeoutSeconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(remoteUrl));
      _applyHeaders(request, null);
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
        _respondNotFound(request);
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
        _respondNotFound(request);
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
          _respondNotFound(request);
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
    if (await _hasContent(file, minBytes: _minAudioBytes)) {
      onCacheHit?.call(cacheKey ?? '', MediaCacheHit.file);
      AppLogger.instance.info(
        LogModule.proxy,
        '音频命中本地文件',
        fields: {
          'bytes': '${await file.length()}',
          'cacheKey': cacheKey ?? '',
          'contentType': entry.contentType ?? _guessAudioType(entry.url),
        },
      );
      await _serveFile(
        request,
        file,
        contentType: entry.contentType ?? _guessAudioType(entry.url),
      );
      return;
    }
    if (localOnly) {
      // 纯本地登记却找不到文件（被容量淘汰等）：让播放器走重新取链。
      AppLogger.instance.warn(
        LogModule.proxy,
        '本地登记却找不到音频文件，返回 404',
        fields: {'cacheKey': cacheKey ?? '', 'file': entry.cacheId},
      );
      _respondNotFound(request);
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
        _respondNotFound(request);
        return;
      }
      remoteUrl = resolved.url;
      headers = resolved.headers;
    }

    var resolvedEntry = _RemoteEntry(
      url: remoteUrl,
      cacheId: entry.cacheId,
      headers: headers,
    );
    final expired = await _proxyAudio(request, resolvedEntry, file);
    // 链接过期：就地淘汰缓存并重新取链（可能走兜底），对播放器透明。
    if (expired && cacheKey != null) {
      MediaLinkCache.instance?.remove(cacheKey);
      final retried = await _resolveRemote(cacheKey);
      if (retried == null) {
        _respondNotFound(request);
        return;
      }
      resolvedEntry = _RemoteEntry(
        url: retried.url,
        cacheId: entry.cacheId,
        headers: retried.headers,
      );
      // 第二次仍过期就不再重试（避免死循环），直接让播放器拿到 404，
      // 否则这条响应永远不会被关闭，iOS 上会不断泄漏文件句柄。
      final expiredAgain = await _proxyAudio(request, resolvedEntry, file);
      if (expiredAgain) {
        MediaLinkCache.instance?.remove(cacheKey);
        _respondNotFound(request);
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
      if (source == null) return null;
      if (source.cacheable) {
        MediaLinkCache.instance?.put(cacheKey, source.url, source.headers);
      }
      return source;
    } catch (e) {
      AppLogger.instance.error(
        LogModule.proxy,
        '代理取链失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 取链进度回调（UI 用它显示「正在取链 / 兜底」文案）。
  void Function(String cacheKey, MediaResolveProgress progress)?
  onResolveProgress;

  /// 把远端音频边转发给播放器边写盘（支持断点续传）。
  ///
  /// 未完成的下载统一写 `<cacheId>.downloading`，全部收完才 rename 成
  /// `<cacheId>.audio`：查缓存只认后者，因此半截文件永远不会被当成可播资源。
  Future<bool> _proxyAudio(
    HttpRequest request,
    _RemoteEntry entry,
    File cacheFile,
  ) async {
    final client = _newHttpClient();
    IOSink? sink;
    final part = File('${cacheFile.path}.downloading');
    final partMeta = File('${part.path}.meta');
    var resumable = false;
    // 416（续传偏移超出上游范围）时丢弃残片从头重来，最多一次。
    var retriedFromZero = false;
    try {
      var resumeFrom = await _hasContent(part) ? await part.length() : 0;

      // 残片必须来自同一条远端地址才能续传：链接缓存失效后重新取链会拿到
      // 新 URL，新旧地址可能指向不同节点/不同编码，拼接出来就是坏文件，
      // 而且一旦 rename 成正式缓存，之后每次本地命中都会播这个坏文件。
      if (resumeFrom > 0) {
        var sameSource = false;
        try {
          if (await partMeta.exists()) {
            sameSource = (await partMeta.readAsString()).trim() == entry.url;
          }
        } catch (_) {
          // 读不到就当作来源unknown，保守丢弃。
        }
        if (!sameSource) {
          try {
            await part.delete();
          } catch (_) {}
          resumeFrom = 0;
        }
      }

      final rawRange = request.headers.value(HttpHeaders.rangeHeader)?.trim();
      // `bytes=0-` 就是「从头整段拉」：不转发 Range，让上游返回 200 全量，
      // 这样首次播放也能边播边存；真正的拖动（带具体区间）才原样透传。
      final fullFromStart = rawRange == null || rawRange == 'bytes=0-';

      HttpClientResponse upstream;
      while (true) {
        final upstreamRequest = await client.getUrl(Uri.parse(entry.url));
        _applyHeaders(upstreamRequest, entry.headers);
        if (!fullFromStart) {
          upstreamRequest.headers.set(HttpHeaders.rangeHeader, rawRange);
        } else if (resumeFrom > 0) {
          upstreamRequest.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=$resumeFrom-',
          );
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
            'resumeFrom': '$resumeFrom',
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
          // 残片可能来自旧链接，续传没有意义，丢弃。
          try {
            if (await part.exists()) await part.delete();
          } catch (_) {
            // 忽略。
          }
          // 上游连接必须彻底释放：iOS 上泄漏会迅速耗尽文件句柄。
          client.close(force: true);
          // 不关闭客户端响应：交给调用方重新取链后再写。
          return true;
        }

        // 416 = 续传偏移超出了上游文件范围（残片比上游还长，或上游换了
        // 文件、链接指向了另一份内容）。这个时候残片已经没法用，必须丢掉
        // 从头重下——否则会把上游那段 text/html 错误页原样转给播放器，mpv
        // 解不开就报 `Failed to open`。这正是「播过一次之后，冷启动再播这首
        // 就失败」：上次边播边存留下的 `.downloading` 残片还在，重启后
        // resumeFrom 直接用了它的长度。
        if (upstream.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
            resumeFrom > 0 &&
            !retriedFromZero) {
          await upstream.drain<void>();
          AppLogger.instance.warn(
            LogModule.proxy,
            '续传偏移超出上游范围，丢弃残片从头重下',
            fields: {
              'host': hostOf(entry.url),
              'resumeFrom': '$resumeFrom',
              'cacheKey': entry.cacheKey ?? '',
            },
          );
          try {
            if (await part.exists()) await part.delete();
            if (await partMeta.exists()) await partMeta.delete();
          } catch (_) {
            // 删不掉也继续：下面从头请求，残片会被 FileMode.write 覆盖。
          }
          resumeFrom = 0;
          retriedFromZero = true;
          continue;
        }
        break;
      }

      // 上游不认续传（回 200 全量）时只能重下。
      if (resumeFrom > 0 && upstream.statusCode != HttpStatus.partialContent) {
        resumeFrom = 0;
        try {
          if (await part.exists()) await part.delete();
        } catch (_) {
          // 忽略。
        }
      }
      // 只有「我们主动为本地残片续传」才算 resumable。客户端带非零 Range（拖动）
      // 时 206 是上游响应那个区间，不是给我们的续传——若误判成 resumable，
      // 会回错状态码、把 `part[0..resumeFrom)` 补进拖动响应造成内容错位，
      // 并把拖动区间的数据 append 进缓存文件。
      resumable =
          fullFromStart &&
          resumeFrom > 0 &&
          upstream.statusCode == HttpStatus.partialContent;

      final response = request.response;
      final length = upstream.contentLength;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      // 同上：转发流也强制短连接，避免并发 Range 请求堆积句柄。
      response.headers.set(HttpHeaders.connectionHeader, 'close');
      final contentTypeHeader =
          upstream.headers.contentType?.toString() ??
          _guessAudioType(entry.url);
      response.headers.set(HttpHeaders.contentTypeHeader, contentTypeHeader);

      if (resumable) {
        // 从断点续传时告诉播放器真实的总长度与起点。
        final total = length >= 0 ? resumeFrom + length : -1;
        response.statusCode = HttpStatus.ok;
        if (total >= 0) {
          response.headers.contentLength = total;
        }
        // 播放器从 0 请求，需要把已有的残片先补上。
        await response.addStream(part.openRead(0, resumeFrom));
      } else {
        response.statusCode = upstream.statusCode;
        final contentRange = upstream.headers.value(
          HttpHeaders.contentRangeHeader,
        );
        if (contentRange != null) {
          response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
        }
        if (length >= 0) response.headers.contentLength = length;
      }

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
          _looksLikeAudio(mime);
      if (cacheable) {
        await cacheFile.parent.create(recursive: true);
        sink = part.openWrite(
          mode: resumable ? FileMode.append : FileMode.write,
        );
        // 记录这份残片的来源地址，下次续传前比对（见上方 sameSource 判断）。
        if (!resumable) {
          try {
            await partMeta.writeAsString(entry.url, flush: true);
          } catch (_) {
            // 写不了 meta 只是失去续传能力，不影响本次落盘。
          }
        }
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
      await for (final chunk in upstream.timeout(_readTimeout)) {
        if (clientGone) break;
        received += chunk.length;
        response.add(chunk);
        sink?.add(chunk);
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
        // 客户端中途断开（拖动/切歌）不代表下载失败：残片留着下次续传。
        final finished =
            !clientGone && (length < 0 || received >= length || resumable);
        if (finished) {
          try {
            if (await cacheFile.exists()) {
              await part.delete();
            } else {
              await part.rename(cacheFile.path);
            }
            // 记下真实 MIME：下次纯本地命中时用它，别一律猜成 audio/mpeg。
            entry.contentType = upstream.headers.contentType?.toString();
            unawaited(enforceLimit());
          } catch (e) {
            AppLogger.instance.warn(
              LogModule.storage,
              '归档音频缓存失败',
              fields: {'kind': describeError(e)},
              exception: e,
            );
          }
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

  /// 这些状态码通常意味着「URL 签名失效」，需要重新向音源取链。
  static bool _isLinkExpired(int statusCode) =>
      statusCode == HttpStatus.unauthorized ||
      statusCode == HttpStatus.forbidden ||
      statusCode == HttpStatus.notFound ||
      statusCode == HttpStatus.gone;

  Future<void> _serveCover(HttpRequest request, _RemoteEntry entry) async {
    final file = _coverFile(entry.cacheId);
    if (await _hasContent(file, minBytes: _minCoverBytes)) {
      await _serveFile(request, file, contentType: _guessImageType(entry.url));
      return;
    }

    // 负缓存：刚失败的地址短时间内不再重试。
    //
    // 列表/播放页会对同一张封面反复发请求，证书不匹配这类失败在短时间内
    // 不可能自愈；不拦住的话日志会被同一条错误刷屏，真正的问题反而被淹没。
    final failedAt = _coverFailures[entry.cacheId];
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < _coverFailureTtl) {
      _respondNotFound(request);
      return;
    }

    final client = _newHttpClient();
    try {
      final upstreamRequest = await client.getUrl(Uri.parse(entry.url));
      _applyHeaders(upstreamRequest, entry.headers);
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
        _respondNotFound(request);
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
        upstream.headers.contentType?.toString() ?? _guessImageType(entry.url),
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
      _coverFailures[entry.cacheId] = DateTime.now();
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
      _respondNotFound(request);
    } finally {
      client.close(force: true);
    }
  }

  /// 封面下载失败的记录（cacheId → 失败时间）。
  final Map<String, DateTime> _coverFailures = {};

  /// 失败后多久允许重试。
  static const Duration _coverFailureTtl = Duration(minutes: 10);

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
    final range = _parseRange(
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
    await response.close();
  }

  // -------------------------------------------------------------------------
  // 工具
  // -------------------------------------------------------------------------

  File _coverFile(String cacheId) => File(
    '${_root.path}${Platform.pathSeparator}cover'
    '${Platform.pathSeparator}$cacheId',
  );

  void _applyHeaders(HttpClientRequest request, Map<String, String>? headers) {
    const defaultUa =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) '
        'Chrome/120.0.0.0 Safari/537.36';
    // UA 大小写不敏感：MusicFree 插件常写成小写 `user-agent`，
    // 只精确匹配 `User-Agent` 会让防盗链 UA 丢失，CDN 直接回 403。
    String? userAgent;
    headers?.forEach((key, value) {
      if (key.toLowerCase() == 'user-agent') userAgent = value;
    });
    request.headers.set(
      HttpHeaders.userAgentHeader,
      (userAgent != null && userAgent!.trim().isNotEmpty)
          ? userAgent!
          : defaultUa,
    );
    headers?.forEach((key, value) {
      final lower = key.toLowerCase();
      if (lower == 'user-agent' || lower == 'range') return;
      try {
        request.headers.set(key, value);
      } catch (_) {
        // 非法头（如 Host）忽略。
      }
    });
  }

  Future<bool> _hasContent(File file, {int minBytes = 1}) async {
    try {
      return await file.exists() && await file.length() >= minBytes;
    } catch (_) {
      return false;
    }
  }

  /// 上游响应是否可能是音频（用于决定要不要落盘）。
  ///
  /// 有些 CDN 会返回 application/octet-stream，也一并放行；html/json 等错误页
  /// 则明确排除。
  bool _looksLikeAudio(String mimeType) {
    if (mimeType.isEmpty) return true;
    final lower = mimeType.toLowerCase();
    return lower.startsWith('audio/') ||
        lower.startsWith('video/') ||
        lower == 'application/octet-stream' ||
        lower == 'binary/octet-stream';
  }

  void _respondNotFound(HttpRequest request) {
    unawaited(() async {
      try {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      } catch (_) {
        // 忽略。
      }
    }());
  }

  (int, int)? _parseRange(String? header, int total) {
    if (header == null || !header.startsWith('bytes=')) return null;
    final spec = header.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final startText = spec.substring(0, dash).trim();
    final endText = spec.substring(dash + 1).trim();
    var start = startText.isEmpty ? -1 : int.tryParse(startText) ?? -1;
    var end = endText.isEmpty ? -1 : int.tryParse(endText) ?? -1;
    if (start < 0 && end > 0) {
      // 后缀范围：最后 end 个字节。
      start = total - end;
      end = total - 1;
    } else if (start >= 0 && end < 0) {
      end = total - 1;
    }
    if (start < 0 || start >= total) return null;
    if (end >= total) end = total - 1;
    if (end < start) return null;
    return (start, end);
  }

  String _guessAudioType(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (path.endsWith('.flac')) return 'audio/flac';
    if (path.endsWith('.m4a') || path.endsWith('.mp4')) return 'audio/mp4';
    if (path.endsWith('.ogg') || path.endsWith('.opus')) return 'audio/ogg';
    if (path.endsWith('.wav')) return 'audio/wav';
    return 'audio/mpeg';
  }

  String _guessImageType(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (path.endsWith('.png')) return 'image/png';
    if (path.endsWith('.webp')) return 'image/webp';
    if (path.endsWith('.gif')) return 'image/gif';
    return 'image/jpeg';
  }

  String _hash(String input) => md5.convert(utf8.encode(input)).toString();
}
