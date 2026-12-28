import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/media/media_contract.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../filesource/domain/file_source.dart';
import 'audio_cache_task.dart';
import 'media_cache_index.dart';
import 'media_duration_probe.dart';
import 'media_link_cache.dart';
import 'media_proxy_http_utils.dart';
import 'media_proxy_models.dart';
import 'resolve_failure_counter.dart';

export 'audio_cache_task.dart';
export 'media_link_cache.dart';
export 'media_proxy_models.dart';

part 'media_proxy/archive_bridge.dart';
part 'media_proxy/audio_downloader.dart';
part 'media_proxy/audio_stream_handler.dart';
part 'media_proxy/cache_manager.dart';
part 'media_proxy/cover_proxy.dart';
part 'media_proxy/diagnostics.dart';
part 'media_proxy/download_fetcher.dart';
part 'media_proxy/file_source_proxy.dart';
part 'media_proxy/resolve_tracker.dart';
part 'media_proxy/track_registry.dart';

/// 本地媒体代理服务。
///
/// 播放器与封面统一指向 `http://127.0.0.1:<port>/...`，由服务端负责：
///   - 带上音源要求的防盗链头去远端取流（播放器不接触这些头）；
///   - 音频边播边存（完整 200 响应落盘，下次同曲直接读本地）；
///   - 支持 Range 断点/拖动，保证 seek 可用；
///   - 封面下载并落盘缓存。
///
/// 具体实现按职责拆在同 library 的 `part` 文件里（`media_proxy/`）：
/// 路由与流式响应、缓存任务、取链与失败计数、封面代理、文件源、缓存清理、
/// 归档桥接、曲目登记。
class MediaProxyServer {
  MediaProxyServer._(this._server, this._root, this._secret);

  /// 由 main() 启动后注入；未启动时为 null（回退到直连远端地址）。
  static MediaProxyServer? instance;

  /// 播放链接缓存端口（启动时由装配层注入；未注入时回退到全局实例，
  /// 兼容只设置 [MediaLinkCache.instance] 的现有测试）。
  MediaLinkStore? linkCache;

  /// 实际使用的链接缓存端口。
  MediaLinkStore? get _linkStore => linkCache ?? MediaLinkCache.instance;

  /// 每个进程随机生成的路径口令。
  ///
  /// 服务只监听 127.0.0.1，但本机其它程序仍可访问；URL 里带上不可猜的随机段
  /// 后，外部程序拿不到口令就无法借用代理（也无法读取缓存）。
  final String _secret;

  final HttpServer _server;

  /// LAN 监听（DLNA 投送时按需开启）；未开启时为 null。
  ///
  /// 默认只监听 127.0.0.1，避免把代理暴露到局域网。投送 DLNA 渲染器时
  /// 才绑定 `InternetAddress.anyIPv4` 的同端口，供同网段设备拉流；
  /// 路径仍带随机 [_secret]，局域网里其它设备猜不到口令。
  HttpServer? _lanServer;

  /// 当前选中的局域网 IPv4 地址（开启 LAN 监听后可用）。
  String? _lanAddress;

  final Directory _root;

  /// 边播边存少于该字节数视为不可用（避免把错误页落盘当音频）。
  static const int _minAudioBytes = 1024;

  static const int _minCoverBytes = 128;

  /// 上游「多久没数据」算超时，避免连接挂在半死不活的 CDN 上。
  static const Duration _readTimeout = Duration(seconds: 20);

  /// 等待封面并发槽位的最长时间。超时说明前面的封面请求已被半死连接
  /// 或后台冻结卡住，继续等会让整页封面永久空白。
  static const Duration _coverSlotTimeout = Duration(seconds: 20);

  /// 缓存任务等待上游响应头的最长时间。
  ///
  /// 建连成功但上游迟迟不返回响应头时，请求会永远挂在 `waitForHeaders`，
  /// 播放器看到的只是 404/超时；超过这个时间按取链失败处理，让恢复逻辑
  /// 能重新取链，而不是一直占着同一个 cacheId。
  static const Duration _headersTimeout = Duration(seconds: 45);

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  /// 局域网访问地址前缀；未开启 LAN 监听时为 null。
  String? get lanBaseUrl {
    final ip = _lanAddress;
    final server = _lanServer;
    if (ip == null || server == null) return null;
    return 'http://$ip:${server.port}';
  }

  /// 是否已开启 LAN 监听。
  bool get lanListening => _lanServer != null;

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
  /// [cacheKey] 是曲目的稳定缓存键（曲目代理地址 / [streamUrl] 生成的
  /// 地址都会带；只有无法还原曲目的请求为 null）；[cacheId] 是磁盘缓存文件名。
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

  Future<void>? _enforceFuture;

  /// 未完成的 `.downloading` 残片保留多久后清理。
  static const Duration _partTtl = Duration(hours: 24);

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
      proxy._listen(server);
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

  /// 运行期曲目上下文：cacheKey → 最近一次解析到的曲目信息。
  ///
  /// 仅用于「取链、声明时长、归档认领」这类运行期协作，**不是代理地址的
  /// 登记表**：地址本身由音乐信息自描述，条目被挤出或进程重启后，已入库
  /// 曲目仍可通过 [trackLookup] 查库还原，未入库曲目按当前播放上下文还原。
  final Map<String, TrackRef> _tracks = {};

  /// 运行期曲目上下文上限（按最近使用淘汰，防止长时间运行无界增长）。
  static const int _maxTrackContext = 256;

  /// 最近一次取链失败的原因（按 cacheKey）；成功取链后清除。
  ///
  /// 只在任务真正失败时随进度上报给播放层，不参与播放流程决策。
  final Map<String, Object> _lastResolveErrors = {};

  /// 归档后原 `/media?type=track` 地址改指向本地归档文件（cacheKey → 路径）。
  ///
  /// 正在播放的播放器后续 seek 仍请求原地址；进程重启后不会命中这里，
  /// 重新点播会走曲目的本地来源（`type=local`）。
  final Map<String, String> _localOverrides = {};

  /// 本地归档覆盖表上限（按插入顺序淘汰，防止长时间运行无界增长）。
  static const int _maxLocalOverrides = 256;

  /// 按 URL 里的音乐信息还原曲目（已入库按 id 查库、未入库按 identity
  /// 查当前播放上下文），由上层注入。
  MediaTrackLookup? trackLookup;

  /// 把曲目放进运行期上下文（有界，最近使用的在队尾）。
  void _rememberTrack(String cacheKey, TrackRef track) {
    if (cacheKey.isEmpty) return;
    _tracks.remove(cacheKey);
    _tracks[cacheKey] = track;
    while (_tracks.length > _maxTrackContext) {
      _tracks.remove(_tracks.keys.first);
    }
  }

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

  /// 已探测出的时长（key：cacheId 或 `local:<path>`），避免重复读容器头尾。
  final Map<String, Duration> _probedDurations = {};

  /// 正在进行的补探测（同上 key，单飞复用 Future）。
  final Map<String, Future<Duration?>> _durationProbeFutures = {};

  /// 音频归档成功后的回调（「边听边存」用）。
  ///
  /// 归档服务把本地来源写进媒体库后，把最新的曲目实体传回来；播放层据此
  /// 刷新内存中的队列与当前曲目，避免下次重播时还拿着没有本地来源的旧对象
  /// 重新下载一遍。
  void Function(String cacheKey, Track track)? onAudioArchived;

  /// 活跃读取计数：同一缓存文件被多个 Range / 整段请求同时读时累计。
  final Map<String, int> _activeAudioReaders = {};

  final Map<String, List<Completer<void>>> _audioReaderWaiters = {};

  File _audioFile(String cacheId) =>
      File('${_audioDir.path}${Platform.pathSeparator}$cacheId.audio');

  /// 同一缓存键正在进行的取链。
  final Map<String, Future<ProxiedSource?>> _resolving = {};

  /// 正在运行的独立缓存任务（按 cacheId 单飞）。
  final Map<String, AudioCacheTask> _cacheTasks = {};

  /// 非零 Range 等待缓存追上目标位置的最长时间；超时则回退为上游透传。
  ///
  /// m4a/mp4 的 moov 在文件尾，播放器常对尾部发 Range；如果缓存慢，
  /// 不能把请求无限挂住，超时直接让上游回该区间（不写盘）。
  static const Duration _rangeWaitTimeout = Duration(seconds: 5);

  /// 取链进度回调（UI 用它显示「正在取链 / 兜底」文案）。
  void Function(String cacheKey, MediaResolveProgress progress)?
  onResolveProgress;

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

  String _hash(String input) => md5.convert(utf8.encode(input)).toString();

  /// 选取一个可用的局域网 IPv4 地址。
  ///
  /// 跳过回环与链路本地地址；优先非虚拟网卡（Wireless/Ethernet/以太网/无线），
  /// 找不到时退回第一个非回环 IPv4。平台不支持枚举或没有网络时返回 null。
  static Future<String?> pickLanIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final candidates = <({String name, String ip})>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (addr.isLoopback || addr.isLinkLocal) continue;
          candidates.add((name: iface.name, ip: ip));
        }
      }
      if (candidates.isEmpty) return null;
      final preferred = candidates.firstWhere((c) {
        final n = c.name.toLowerCase();
        return n.contains('wlan') ||
            n.contains('wi-fi') ||
            n.contains('wifi') ||
            n.contains('en') ||
            n.contains('eth') ||
            c.name.contains('以太网') ||
            c.name.contains('无线');
      }, orElse: () => candidates.first);
      return preferred.ip;
    } catch (_) {
      return null;
    }
  }

  /// 构造统一的本地代理地址：`/<secret>/media?type=...&...`。
  ///
  /// 所有资源都走同一个入口，由 `type` 区分（track / library / local /
  /// filesrc / direct / cover）。参数用 [Uri] 自动编码，地址只由资源信息
  /// 决定，可长期复算，不依赖内存登记表。
  String _mediaUrl(Map<String, String> params, {String? base}) {
    final root = base ?? baseUrl;
    return Uri.parse('$root/$_secret/media')
        .replace(queryParameters: params)
        .toString();
  }

  /// 构造局域网前缀下的同一地址（路径与参数与本地地址完全一致）。
  String? _lanMediaUrl(Map<String, String> params) {
    final base = lanBaseUrl;
    if (base == null) return null;
    return _mediaUrl(params, base: base);
  }

  /// 把请求头编码成 URL 安全的 base64（直链回退路径用）。
  static String _encodeHeaders(Map<String, String>? headers) {
    if (headers == null || headers.isEmpty) return '';
    final bytes = utf8.encode(jsonEncode(headers));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  /// 解码直链回退路径里的请求头；损坏时按无头处理。
  static Map<String, String>? _decodeHeaders(String? encoded) {
    if (encoded == null || encoded.isEmpty) return null;
    try {
      final padded = encoded.padRight(
        encoded.length + (4 - encoded.length % 4) % 4,
        '=',
      );
      final decoded = jsonDecode(utf8.decode(base64Url.decode(padded)));
      if (decoded is! Map) return null;
      return <String, String>{
        for (final entry in decoded.entries) '${entry.key}': '${entry.value}',
      };
    } catch (_) {
      return null;
    }
  }

  /// 曲目 URL 的公共参数：已入库带库 id，未入库带来源 identity。
  Map<String, String> _trackParams(
    String cacheKey, {
    required Track item,
    required String quality,
    bool auto = false,
  }) {
    final params = <String, String>{
      'type': item.id != null ? 'library' : 'track',
      'k': cacheKey,
      'q': quality,
      if (auto) 'auto': '1',
    };
    if (item.id != null) params['id'] = '${item.id}';
    final identity = item.identity;
    if (identity.isNotEmpty) params['identity'] = identity;
    return params;
  }

  /// 生成远端直链的代理地址（地址与请求头都编码在 URL 里）。
  String streamUrl(
    String cacheKey,
    String remoteUrl,
    Map<String, String>? headers,
  ) {
    final encodedHeaders = _encodeHeaders(headers);
    return _mediaUrl({
      'type': 'direct',
      'k': cacheKey,
      'u': remoteUrl,
      if (encodedHeaders.isNotEmpty) 'h': encodedHeaders,
    });
  }

  /// 生成一首歌的稳定本地播放地址。
  ///
  /// 地址由曲目身份（已入库用媒体库 id、未入库用来源 identity）、音质、
  /// 是否自动切歌决定，不依赖任何内存登记表：长时间后台、条目被挤出或
  /// 进程重启后，按同一首音乐信息仍会得到同一条地址。
  ///
  /// 真正的「查缓存 → 查链接 → 取链 → 兜底」都在代理收到请求后完成，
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
    _rememberTrack(
      cacheKey,
      TrackRef(item: item, quality: quality, auto: auto),
    );
    return _mediaUrl(
      _trackParams(cacheKey, item: item, quality: quality, auto: auto),
    );
  }

  /// 为本地音乐库里的音频文件生成代理地址。
  ///
  /// 返回 null 表示文件不存在或代理不可用。地址只由文件路径决定，可长期
  /// 复算。
  String? localFileUrl(String path) {
    if (path.isEmpty) return null;
    final file = File(path);
    if (!_hasContentSync(file)) return null;
    return _mediaUrl({'type': 'local', 'path': path});
  }

  /// 为文件源来源生成一个本地 HTTP 地址（Range 由代理调用
  /// `FileSource.openRead` 转发）。
  ///
  /// 返回 null 表示文件源不存在或不可用。文件源 id、路径、CUE 区间都在
  /// URL 里，不依赖内存登记表。
  String? fileSourceUrl(
    String cacheKey, {
    required int fileSourceId,
    required String path,
    int startMs = 0,
    int? endMs,
  }) {
    if (path.isEmpty) return null;
    return _mediaUrl({
      'type': 'filesrc',
      'k': cacheKey,
      'src': '$fileSourceId',
      'path': path,
      if (startMs > 0) 'start': '$startMs',
      if (endMs != null) 'end': '$endMs',
    });
  }

  /// 本地命中时判定内容类型：**以缓存文件的实际内容为准**。
  ///
  /// 不记录上游 `Content-Type`：套壳/撒谎的源并不少见（给 FLAC 套 ID3 头却
  /// 报 audio/mpeg），照抄它只会把错误延续下去。文件本身带着格式标识，读它
  /// 才可靠——而且读文件本来就是播放这一步要做的事，顺手读 12 字节即可。
  ///
  /// 嗅探不出来（罕见的私有封装）才退回内存条目或按地址猜。
  Future<String> _localContentType(RemoteEntry entry) async {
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
      return file.existsSync() &&
          file.lengthSync() >= MediaProxyServer._minAudioBytes;
    } catch (_) {
      return false;
    }
  }

  /// 取某首曲目缓存的容器时长（毫秒级 Duration）。
  ///
  /// 优先用缓存索引里由代理解析并写入的真实容器时长；索引缺失（旧缓存、
  /// 尚未探测）时退回曲目登记时声明的时长。播放器与 DLNA 统一从代理读取
  /// 时长，不各自解析文件或猜测。
  Duration? cachedDuration(String cacheKey) {
    if (cacheKey.isEmpty) return null;
    final cacheId = _hash('audio:$cacheKey');
    final indexed = _cacheIndex?.durationOf(cacheId);
    if (indexed != null) return indexed;
    final memo = _probedDurations[cacheId];
    if (memo != null) return memo;
    final declared = _tracks[cacheKey]?.item.duration;
    if (declared != null && declared > Duration.zero) return declared;
    return null;
  }

  /// 生成封面代理地址（同一远端地址复用同一缓存文件）。
  ///
  /// 远端地址编码在 URL 里，不再写内存登记表；长时间后台后地址仍有效。
  String coverUrl(String remoteUrl) {
    return _mediaUrl({'type': 'cover', 'url': remoteUrl});
  }
}
