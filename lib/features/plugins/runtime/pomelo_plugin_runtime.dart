import 'package:flutter/services.dart' show rootBundle;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/comment.dart';
import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/media_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';

import '../compat/comment_adapter.dart';
import '../compat/lyric_adapter.dart';
import '../compat/media_adapter.dart';
import '../compat/source_adapter.dart';
import '../compat/track_adapter.dart';
import '../domain/plugin_load_result.dart';
import '../domain/plugin_source.dart';
import 'plugin_worker.dart';

export '../domain/plugin_load_result.dart';

/// 统一插件运行时（主 isolate 侧门面）。
///
/// 每个插件一个 QuickJS 引擎，运行在**独立 Isolate** 中：插件里的死循环、
/// 无限递归或卡死的 Promise 都不会冻结 UI。宿主通过端口用 JSON 协议通信。
///
/// - 自有格式：`module.exports = { platform, search, getMediaSource, ... }`
/// - LX 脚本：`lx.on('request', ...)` + `lx.send('inited', ...)`，由兼容层
///   包装成同形导出（只提供 `getMediaSource`）。
class PomeloPluginRuntime {
  PomeloPluginRuntime._(this._host);

  final PluginHost _host;

  /// 当前插件格式：`pm` / `musicfree` / `lx`。
  String format = 'musicfree';

  /// PM 插件的声明 id。
  String pluginId = '';

  /// 归属插件信息：由上层在创建运行时后注入，用于把插件条目转成宿主模型。
  TrackOrigin? origin;

  TrackOrigin get _origin =>
      origin ?? TrackOrigin(pluginId: pluginId, platform: '', isPm: isPm);

  bool get isPm => format == 'pm';

  /// LX 脚本声明的源（`kw/kg/tx/wy/mg/qs…`）。
  Map<String, dynamic> sources = {};

  /// 源 → 音质列表。
  Map<String, List<String>> qualitys = const {};

  /// 插件支持的搜索类型（空 = 不限制）。
  List<String> supportedSearchTypes = const [];

  /// LX 上报的更新提示。
  Map<String, dynamic>? updateAlert;

  /// 插件声明的缓存控制（`cache` / `no-cache` / `no-store`）。
  String cacheControl = '';

  /// 插件声明的用户变量定义（`[{key, name, hint}]`）。
  List<Map<String, dynamic>> userVariableDefs = const [];

  /// 插件声明的操作提示（`{ 方法名: [提示文本] }`）。
  Map<String, List<String>> pluginHints = const {};

  bool initialized = false;
  String? initError;

  bool _disposed = false;

  /// 每次成功调用回调一次（上层可据此做闲置回收计时）。
  void Function()? onActivity;

  /// 插件反射出的已实现方法集合（含可选的 `getRecommend`）。
  List<String> supportedMethods = const [];

  /// 插件实现了 `loginRefresh` 时置真：`AUTH_EXPIRED` 会自动尝试续期一次。
  bool supportsLoginRefresh = false;

  /// 续期成功后的持久化回调（凭证与可选的资料）。
  Future<void> Function(
    Map<String, dynamic> credentials,
    Map<String, dynamic>? profile,
  )?
  onAuthRefreshed;

  /// 进行中的续期。并发遇到 AUTH_EXPIRED 时共用同一个 Future，
  /// 而不是各自失败。
  Future<bool>? _refreshInFlight;

  /// 创建实例：拉取 fetch polyfill 后启动插件 worker。
  static Future<PomeloPluginRuntime> create({
    // QuickJS 栈预算：默认 -1 = 按 worker 线程实际可用栈自动推导
    // （Windows 读 OS 栈边界，扣 1MB 余量；非 Windows 退回 1MB）。
    // 之所以不拍固定值：插件 JS 与 Dart/FFI 共用同一根线程栈，Babel 编译
    // 产物单帧可达上万字节，固定 1MB 会在深调用链上刚好卡线（实测 56 帧
    // 吃满 1MB，报 RangeError）。正数仍可按需显式指定（测试用）。
    // 绝对安全由 quickjs.c 的 update_stack_limit 钳制兜底：limit 不低于
    // OS 栈底 + 64KB，溢出以 JS RangeError 抛出，不打穿进程栈。
    int stackSize = -1,
    int? memoryLimit = 64 * 1024 * 1024,
    String storageOwnerId = '',
    void Function(String tag, String message, {String level})? onLog,
  }) async {
    final polyfill = await rootBundle.loadString(
      'packages/quickjs_engine/assets/js/fetch.js',
    );
    // worker Isolate 里拿不到 path_provider，存储目录必须在这里算好传进去。
    final support = await getApplicationSupportDirectory();
    final host = await PluginHost.spawn(
      fetchPolyfill: polyfill,
      stackSize: stackSize,
      memoryLimit: memoryLimit,
      appVersion: _appVersion(),
      os: _platformName(),
      storageDir: '${support.path}/plugins/storage',
      storageOwnerId: storageOwnerId,
    );
    host.onLog = onLog;
    final runtime = PomeloPluginRuntime._(host);
    // worker 异常退出/超时被杀：把 runtime 置为已释放并通知上层重建，
    // 避免停留在「所有调用都抛已关闭」的假死态，最长要 10 分钟才自愈。
    host.onClosed = () {
      runtime._disposed = true;
      runtime.onFatalClose?.call();
    };
    return runtime;
  }

  /// worker 因超时/异常被终止时的回调（上层据此 invalidate provider 重建）。
  void Function()? onFatalClose;

  /// 宿主版本号，对应 MusicFree 的 `env.appVersion`。
  ///
  /// 需要在主 isolate 读取（worker 里拿不到平台通道）；未预取时降级为空串。
  static String _appVersion() => _cachedAppVersion ?? '';

  static String? _cachedAppVersion;

  /// 宿主版本号（未预取时为空串）。
  static String get hostVersion => _cachedAppVersion ?? '';

  /// 预取宿主版本号（`main()` 启动时调用一次即可）。
  static Future<void> primeAppVersion() async {
    if (_cachedAppVersion != null) return;
    try {
      final info = await PackageInfo.fromPlatform();
      _cachedAppVersion = info.version;
    } catch (_) {
      _cachedAppVersion = '';
    }
  }

  /// 与 MusicFree 一致：`os` 固定为 android（插件普遍按它分支）。
  static String _platformName() => 'android';

  /// 加载插件源码并自动判定格式。
  Future<PluginLoadResult> loadPlugin(
    String source, {
    String name = 'plugin',
    Duration initTimeout = const Duration(seconds: 20),
    Map<String, dynamic> userVariables = const {},
    Map<String, dynamic>? auth,
  }) async {
    final raw = await _host.call(
      'load',
      [source, name, initTimeout.inMilliseconds, userVariables, auth],
      // 初始化本身在 worker 内有超时，这里留出余量。
      timeout: initTimeout + const Duration(seconds: 15),
    );
    final map = Map<String, dynamic>.from(raw as Map);
    format = map['format'] is String ? map['format'] as String : 'musicfree';
    pluginId = '${map['id'] ?? ''}';
    supportedMethods =
        (map['supportedMethods'] as List?)?.map((e) => '$e').toList() ??
        const <String>[];
    supportsLoginRefresh =
        (map['supportedMethods'] as List?)?.contains('loginRefresh') == true;
    sources = map['sources'] is Map
        ? Map<String, dynamic>.from(map['sources'] as Map)
        : const {};
    final rawQualitys = map['qualitys'];
    qualitys = rawQualitys is Map
        ? {
            for (final e in rawQualitys.entries)
              '${e.key}': (e.value as List?)?.map((q) => '$q').toList() ?? [],
          }
        : const {};
    updateAlert = map['updateAlert'] is Map
        ? Map<String, dynamic>.from(map['updateAlert'] as Map)
        : null;
    supportedSearchTypes =
        ((map['supportedSearchTypes'] ?? map['searchTypes']) as List?)
            ?.map((e) => '$e')
            .toList() ??
        const [];
    initialized = map['initialized'] == true;
    initError = map['initError'] is String ? map['initError'] as String : null;
    cacheControl = map['cacheControl'] is String
        ? map['cacheControl'] as String
        : '';
    userVariableDefs =
        (map['userVariables'] as List?)
            ?.whereType<Map>()
            .map((e) => e.cast<String, dynamic>())
            .toList() ??
        const [];
    pluginHints =
        (map['hints'] as Map?)?.map(
          (k, v) => MapEntry(
            '$k',
            (v as List?)?.map((e) => '$e').toList() ?? const <String>[],
          ),
        ) ??
        const {};
    _notifyActivity();

    final pmSources = map['sources'] is List
        ? (map['sources'] as List)
              .map(PluginSource.fromJson)
              .whereType<PluginSource>()
              .toList()
        : const <PluginSource>[];

    return PluginLoadResult(
      isLxCompat: map['isLxCompat'] == true,
      isPm: map['isPm'] == true,
      format: format,
      id: pluginId,
      apiVersion: map['apiVersion'] == null
          ? null
          : '${map['apiVersion']}'.trim(),
      minHostVersion: map['minHostVersion'] is String
          ? map['minHostVersion'] as String
          : null,
      permissions:
          (map['permissions'] as List?)?.map((e) => '$e').toList() ?? const [],
      capabilities:
          (map['capabilities'] as List?)?.map((e) => '$e').toList() ?? const [],
      sources: pmSources,
      settingsSchema:
          (map['settingsSchema'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const [],
      loginMethods:
          (map['loginMethods'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const [],
      homepage: map['homepage'] is String ? map['homepage'] as String : null,
      icon: map['icon'] is String ? map['icon'] as String : null,
      update: map['update'] is Map ? map['update'] as Map : null,
      warning: map['warning'] is String ? map['warning'] as String : null,
      platform: '${map['platform'] ?? map['name'] ?? name}',
      version: '${map['version'] ?? ''}',
      author: '${map['author'] ?? ''}',
      description: '${map['description'] ?? ''}',
      supportedMethods:
          (map['supportedMethods'] as List?)?.map((e) => '$e').toList() ??
          const [],
      srcUrl: map['srcUrl'] is String ? map['srcUrl'] as String : null,
      sourceKeys:
          (map['sourceKeys'] as List?)?.map((e) => '$e').toList() ?? const [],
      qualitys: qualitys,
      updateAlert: updateAlert,
      supportedSearchTypes: supportedSearchTypes,
      defaultSearchType: '${map['defaultSearchType'] ?? ''}',
      cacheControl: cacheControl,
      hints: pluginHints,
      userVariables: userVariableDefs,
    );
  }

  /// 调用插件方法并等待结果。worker 内部串行，避免全局结果位互相覆盖。
  ///
  /// 当插件实现 `loginRefresh` 且方法抛 `AUTH_EXPIRED` 时，自动续期并重试一次。
  Future<dynamic> invoke(
    String method,
    List<dynamic> args, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (_disposed) {
      // 记录是哪个方法打到了已释放的实例：扫码登录这类多步流程里，
      // 若中途 provider 被 invalidate 就会走到这里，光看 UI 报错判断不出来。
      AppLogger.instance.warn(
        LogModule.plugin,
        '调用已释放的插件运行时',
        fields: {'method': method, 'id': pluginId},
      );
      throw StateError('插件运行时已关闭');
    }
    try {
      return await _invokeRaw(method, args, timeout);
    } on PluginCallException catch (e) {
      final canRefresh =
          method != 'loginRefresh' &&
          e.code == 'AUTH_EXPIRED' &&
          supportsLoginRefresh;
      if (!canRefresh) rethrow;
      final refreshed = await _refreshAuth(timeout);
      if (!refreshed) rethrow;
      return await _invokeRaw(method, args, timeout);
    }
  }

  Future<dynamic> _invokeRaw(
    String method,
    List<dynamic> args,
    Duration timeout,
  ) async {
    final result = await _host.call('invoke', [
      method,
      args,
      timeout.inMilliseconds,
    ], timeout: timeout + const Duration(seconds: 5));
    _notifyActivity();
    return result;
  }

  /// 用插件实现的 `loginRefresh` 续期，成功后回灌 JS 状态并持久化。
  ///
  /// **单飞**：并发调用里第一个触发续期的请求真正去刷新，其余请求等同一个
  /// Future 的结果。原来的实现用 `bool _refreshing` 做互斥，并发方看到
  /// 别人正在刷新就 `return false`，于是「续期其实成功了，但它自己的
  /// AUTH_EXPIRED 仍被重抛」——批量取链时会出现随机几首失败。
  Future<bool> _refreshAuth(Duration timeout) {
    return _refreshInFlight ??= _doRefreshAuth(timeout).whenComplete(() {
      _refreshInFlight = null;
    });
  }

  Future<bool> _doRefreshAuth(Duration timeout) async {
    try {
      final raw = await _invokeRaw('loginRefresh', const [{}], timeout);
      final map = raw is Map ? raw.cast<String, dynamic>() : null;
      if (map == null || map['status'] != 'confirmed') return false;
      final credentials = (map['credentials'] as Map?)?.cast<String, dynamic>();
      if (credentials == null || credentials.isEmpty) return false;
      final profile = (map['profile'] as Map?)?.cast<String, dynamic>();
      await _host.call('setAuth', [
        credentials,
      ], timeout: const Duration(seconds: 5));
      await onAuthRefreshed?.call(credentials, profile);
      return true;
    } catch (e) {
      // 续期失败的真实原因（网络错误 / 脚本崩溃 / 运行时已死）要留痕，
      // 否则上层只看到原始 AUTH_EXPIRED 重抛，完全不知道续期为什么失败。
      AppLogger.instance.warn(
        LogModule.plugin,
        '登录续期失败',
        fields: {'plugin': pluginId, 'kind': describeError(e)},
        exception: e,
      );
      return false;
    }
  }

  void _notifyActivity() {
    try {
      onActivity?.call();
    } catch (_) {
      // 回调异常不影响调用本身。
    }
  }

  /// 这次异常是否属于「运行时已死/超时」类致命错误。
  ///
  /// 便捷方法（getTopLists 等）对「插件未实现/普通失败」应静默返回空，但对
  /// 运行时被关闭/超时这类致命错误必须上抛——否则上层永远只看到空结果，
  /// 而真实原因是实例已经不能用了。
  static bool _isFatalRuntimeError(Object error) {
    if (error is! StateError) return false;
    final m = error.message;
    return m.contains('插件运行时已关闭') ||
        m.contains('插件执行超时') ||
        m.contains('插件运行时已退出') ||
        m.contains('插件运行时异常') ||
        m.contains('插件运行时启动失败');
  }

  // ---------------------------------------------------------------------------
  // 便捷方法（全部可选，插件未实现时抛 UnsupportedError）
  // ---------------------------------------------------------------------------

  /// 搜索。
  ///
  /// `music` 返回 [Track]，`lyric` 返回 [LyricCandidate]（歌词版本），
  /// 其余返回 [MediaItem]。
  Future<({List<Object> data, bool isEnd})> search(
    String query, {
    int page = 1,
    String type = 'music',
  }) async {
    // 插件声明了 supportedSearchType 且不含该类型时，直接返回空，不打网络。
    if (supportedSearchTypes.isNotEmpty &&
        !supportedSearchTypes.contains(type)) {
      return (data: const <Object>[], isEnd: true);
    }
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('search', [
        {'query': query, 'page': page, 'type': type},
      ], timeout: const Duration(seconds: 30));
      raw = _pmPage(result);
    } else {
      final result = await invoke('search', [query, page, type]);
      // MusicFree 规范允许 `{isEnd, data}` 与裸数组两种形态；老插件里
      // 直接 `return list` 很常见，只认 Map 会让它们的搜索结果全部丢失。
      raw = _pageResult(result, dataKey: 'data', altKeys: const ['musicList']);
    }
    return (data: _toHostItems(raw.data, type), isEnd: raw.isEnd);
  }

  /// 按搜索类型选择宿主模型。
  List<Object> _toHostItems(List<Map<String, dynamic>> items, String type) {
    switch (type) {
      case 'lyric':
        if (isPm) {
          return [
            for (final item in items)
              ?lyricCandidateFromPlugin(item, pluginId: pluginId),
          ];
        }
        // MusicFree 的 lyric 搜索返回 IMusicItem[]（官方协议）：条目是歌曲，
        // 选中后再用它调 getLyric。原始条目放进 extra，取词时原样回传。
        return [for (final item in items) ?_musicFreeLyricCandidate(item)];
      case 'sheet':
        return [
          for (final item in items)
            mediaItemFromPlugin(item, kind: MediaKind.sheet, origin: _origin),
        ];
      case 'album':
        return [
          for (final item in items)
            mediaItemFromPlugin(item, kind: MediaKind.album, origin: _origin),
        ];
      case 'artist':
        return [
          for (final item in items)
            mediaItemFromPlugin(item, kind: MediaKind.artist, origin: _origin),
        ];
      default:
        return _tracks(items);
    }
  }

  List<Track> _tracks(List<Map<String, dynamic>> items) => [
    for (final item in items) trackFromPlugin(item, origin: _origin),
  ];

  /// MusicFree 歌词搜索条目 → 宿主歌词候选。
  ///
  /// 官方协议里 `type: 'lyric'` 的 `data` 是 `IMusicItem[]`，不是歌词文本；
  /// 用户选中后宿主用它再调一次 `getLyric`。因此整条原始条目必须留在
  /// [LyricCandidate.extra] 里，取词时才能取到用户选的那一版。
  LyricCandidate? _musicFreeLyricCandidate(Map<String, dynamic> item) {
    final track = trackFromPlugin(item, origin: _origin);
    final source = track.primarySource;
    if (source == null || source.id.isEmpty) return null;
    final embedded = embeddedLyricOf(item);
    return LyricCandidate(
      id: source.id,
      // 内嵌歌词不经过插件，此时没有 pluginId。
      pluginId: embedded == null ? pluginId : '',
      title: track.title,
      artists: track.artists,
      duration: track.duration,
      extra: item,
      embedded: embedded,
    );
  }

  List<MediaItem> _sheets(List<Map<String, dynamic>> items) => [
    for (final item in items)
      mediaItemFromPlugin(item, kind: MediaKind.sheet, origin: _origin),
  ];

  /// 把 PM 的 `Page<T>` 转成宿主内部沿用的 `{isEnd, data}`。
  ({List<Map<String, dynamic>> data, bool isEnd}) _pmPage(dynamic result) {
    if (result is Map) {
      final items = result['items'];
      return (
        data: items is List ? _maps(items) : const <Map<String, dynamic>>[],
        isEnd: result['hasMore'] != true,
      );
    }
    if (result is List) {
      return (data: _maps(result), isEnd: true);
    }
    return (data: const <Map<String, dynamic>>[], isEnd: true);
  }

  /// 获取播放地址。取不到返回 null。
  ///
  /// [sourceKey] 不是额外实参：worker 会把它写进条目里，插件侧签名与
  /// MusicFree 一致（只有 `(musicItem, quality)`）。
  Future<MediaSource?> getMediaSource(
    Track track,
    String quality, {
    String? sourceKey,
    TrackSource? trackSource,
  }) async {
    if (isPm) {
      final key = sourceKey ?? trackSource?.sourceKey ?? track.sourceKey;
      final result = await invoke('getMediaSource', [
        {'track': trackPayload(track, source: trackSource), 'quality': quality},
        key,
      ], timeout: const Duration(seconds: 45));
      return mediaSourceFromPlugin(result);
    }
    final item = trackPayloadWithSource(track, sourceKey, source: trackSource);
    final result = await invoke(
      'getMediaSource',
      [item, quality],
      // 与 PM 路径一致给 45s：取链常需多次网络请求，20s 偏紧，超时还会连带
      // 触发「杀 isolate」的连锁代价。
      timeout: const Duration(seconds: 45),
    );
    return mediaSourceFromPlugin(result);
  }

  /// 单曲详情（部分插件会补齐歌词、音质等信息）。
  ///
  /// 插件返回的增量字段会合并回原始条目后再归一，避免丢失原有字段。
  Future<Track?> getMusicInfo(Track track) async {
    final dynamic result;
    if (isPm) {
      result = await invoke('getMusicInfo', [
        {'track': trackPayload(track)},
      ], timeout: const Duration(seconds: 30));
    } else {
      result = await invoke('getMusicInfo', [trackPayload(track)]);
    }
    final detail = result is Map && result['data'] is Map
        ? (result['data'] as Map)
        : (result is Map ? result : null);
    if (detail == null) return null;
    return mergeTrackDetail(track, detail, origin: _origin);
  }

  /// 评论列表（带 `isEnd`，用于判断是否还有下一页）。
  ///
  /// 与 MusicFree 一致：只有显式 `isEnd === false` 才继续翻页；裸数组视为末页。
  Future<({List<Comment> data, bool isEnd})> getMusicComments(
    Track track, {
    int page = 1,
    String sort = 'hot',
  }) async {
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('getMusicComments', [
        {'track': trackPayload(track), 'page': page, 'sort': sort},
      ], timeout: const Duration(seconds: 30));
      raw = _pmPage(result);
    } else {
      final result = await invoke('getMusicComments', [
        trackPayload(track),
        page,
        sort,
      ], timeout: const Duration(seconds: 30));
      if (result is List) {
        raw = (data: _maps(result), isEnd: true);
      } else {
        final list = result is Map
            ? (result['data'] ?? result['comments'])
            : null;
        final isEnd = result is Map ? result['isEnd'] != false : true;
        raw = (
          data: list is List ? _maps(list) : const <Map<String, dynamic>>[],
          isEnd: isEnd,
        );
      }
    }
    return (
      data: [for (final item in raw.data) commentFromPlugin(item)],
      isEnd: raw.isEnd,
    );
  }

  /// 获取歌词。
  ///
  /// 条目自带歌词优先（与 MusicFree 官方一致），否则调用插件；
  /// [sourceKey] 写进条目，LX 包装插件据此选源。
  ///
  /// [candidate] 非空时取指定的那一版（用户在「选择歌词」弹窗里选的），
  /// 插件据此跳过自动匹配。候选里带着产出它的插件私域数据，必须原样回传。
  Future<LyricDoc?> getLyric(
    Track track, {
    String? sourceKey,
    LyricCandidate? candidate,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    // 指定了候选时不能用条目内嵌歌词顶替：用户明确要的是那一版。
    if (candidate == null) {
      final embedded = embeddedLyricOfTrack(track);
      if (embedded != null) return embedded;
    }
    final dynamic result;
    if (isPm) {
      final key = sourceKey ?? track.sourceKey;
      result = await invoke('getLyric', [
        {
          'track': trackPayload(track),
          if (candidate != null) 'candidate': _candidatePayload(candidate),
        },
        key,
      ], timeout: timeout);
    } else {
      // MusicFree：歌词搜索返回的是歌曲条目，候选 extra 里带着原始条目。
      // 取词时必须用它，否则会取成「当前正在播放的那首」。
      // LX 没有候选概念，仍只传曲目。
      final payload = candidate != null && candidate.extra.isNotEmpty
          ? <String, dynamic>{...candidate.extra}
          : trackPayloadWithSource(track, sourceKey);
      if (candidate != null && sourceKey != null) {
        payload['sourceKey'] = sourceKey;
      }
      result = await invoke('getLyric', [payload], timeout: timeout);
    }
    return lyricFromPlugin(result);
  }

  /// 候选 → 插件入参。
  ///
  /// 只回传插件自己要的字段：`extra` 原样带上（插件私域数据），
  /// 其余字段插件取词时用不到。
  Map<String, dynamic> _candidatePayload(LyricCandidate candidate) {
    return {
      'id': candidate.id,
      'title': ?candidate.title,
      if (candidate.artists.isNotEmpty) 'artists': candidate.artists,
      if (candidate.duration != null)
        'duration': candidate.duration!.inMilliseconds / 1000,
      'extra': candidate.extra,
    };
  }

  /// 导入分享的歌单，返回曲目列表。
  Future<List<Track>> importMusicSheet(String url) async {
    final List<Map<String, dynamic>> items;
    if (isPm) {
      final result = await invoke('importMusicSheet', [
        {'url': url},
      ], timeout: const Duration(seconds: 45));
      items = result is List ? _maps(result) : const [];
    } else {
      final result = await invoke('importMusicSheet', [
        url,
      ], timeout: const Duration(seconds: 45));
      final list = result is List
          ? result
          : (result is Map ? (result['data'] ?? result['musicList']) : null);
      items = list is List ? _maps(list) : const [];
    }
    return _tracks(items);
  }

  /// 导入分享的单曲。
  Future<Track?> importMusicItem(String url) async {
    final dynamic result;
    if (isPm) {
      result = await invoke('importMusicItem', [
        {'url': url},
      ], timeout: const Duration(seconds: 45));
    } else {
      result = await invoke('importMusicItem', [
        url,
      ], timeout: const Duration(seconds: 45));
    }
    final detail = result is Map && result['data'] is Map
        ? (result['data'] as Map)
        : (result is Map ? result : null);
    if (detail == null) return null;
    return trackFromPlugin(detail, origin: _origin);
  }

  /// 榜单列表：分组标题 + 榜单条目（按歌单语义展示）。
  Future<List<({String title, List<MediaItem> items})>> getTopLists() async {
    try {
      final dynamic result;
      if (isPm) {
        result = await invoke('getTopLists', [
          const <String, dynamic>{},
        ], timeout: const Duration(seconds: 30));
      } else {
        result = await invoke('getTopLists', []);
      }
      return [
        for (final group in _normalizeTopListGroups(result))
          (
            title: '${group['title'] ?? ''}',
            items: _sheets(_maps(group['items'] as List? ?? const [])),
          ),
      ];
    } catch (e) {
      // 运行时已死/超时属致命错误，上抛让上层重建；其余（未实现/普通失败）静默。
      if (_isFatalRuntimeError(e)) rethrow;
    }
    return const [];
  }

  /// 把 `TopList[]`、`TopListGroup[]` 与 MusicFree 的 `{title, data}` 分组
  /// 统一成 `[{title, items: TopList[]}]`；扁平输入归入单个默认分组。
  static List<Map<String, dynamic>> _normalizeTopListGroups(dynamic result) {
    if (result is! List) return const [];
    final groups = <Map<String, dynamic>>[];
    final flat = <Map<String, dynamic>>[];
    for (final raw in result) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final nested = map['items'] ?? map['data'];
      if (nested is List && nested.any((item) => item is Map)) {
        groups.add({
          'title': '${map['title'] ?? ''}',
          'items': nested
              .whereType<Map>()
              .map((item) => item.cast<String, dynamic>())
              .toList(),
        });
      } else {
        flat.add(map);
      }
    }
    if (flat.isNotEmpty) {
      groups.insert(0, {'title': '', 'items': flat});
    }
    return groups;
  }

  /// 首页推荐位（可选能力）。插件未实现时返回空。
  ///
  /// 插件可以返回扁平 `Sheet[]`，也可以返回 `[{title, items}]` 分组；
  /// 扁平条目归入一个标题为空的分组，由 UI 兜底成「为你推荐」。
  Future<List<RecommendGroup>> getRecommend() async {
    if (!isPm || !supportedMethods.contains('getRecommend')) return const [];
    try {
      final result = await invoke('getRecommend', [
        const <String, dynamic>{},
      ], timeout: const Duration(seconds: 30));
      if (result is List) return _recommendGroups(_maps(result));
    } catch (e) {
      // 推荐位失败不影响首页其它区块；但运行时已死需上抛以便重建。
      if (_isFatalRuntimeError(e)) rethrow;
    }
    return const [];
  }

  /// 把 `getRecommend` 的返回归一成分组列表。
  List<RecommendGroup> _recommendGroups(List<Map<String, dynamic>> items) {
    final groups = <RecommendGroup>[];
    var pending = <Map<String, dynamic>>[];
    void flush() {
      if (pending.isEmpty) return;
      groups.add(RecommendGroup(title: '', items: _sheets(pending)));
      pending = <Map<String, dynamic>>[];
    }

    for (final item in items) {
      final children = item['items'];
      if (children is List && item.containsKey('title')) {
        flush();
        final title = '${item['title'] ?? ''}'.trim();
        final sheets = _sheets(_maps(children));
        if (sheets.isNotEmpty) {
          groups.add(RecommendGroup(title: title, items: sheets));
        }
      } else {
        pending.add(item);
      }
    }
    flush();
    return groups;
  }

  /// 播放上报（可选能力）；宿主在曲目真正出声时调用一次。
  ///
  /// 失败静默：上报只是「尽力而为」，不能影响播放。
  Future<void> reportPlay(Track track) async {
    if (!isPm || !supportedMethods.contains('reportPlay')) return;
    try {
      await invoke('reportPlay', [
        {'track': trackPayload(track)},
      ], timeout: const Duration(seconds: 10));
    } catch (e) {
      // 上报失败不影响播放；但运行时已死需让上层感知。
      if (_isFatalRuntimeError(e)) rethrow;
    }
  }

  Future<List<Track>> getTopListDetail(
    MediaItem topListItem, {
    int page = 1,
  }) async {
    final result = await getTopListDetailPage(topListItem, page: page);
    return result.data;
  }

  /// 榜单详情（带 `isEnd`，用于分页）。
  Future<({List<Track> data, bool isEnd})> getTopListDetailPage(
    MediaItem topListItem, {
    int page = 1,
  }) async {
    final raw = await _topListDetailRaw(topListItem, page: page);
    return (data: _tracks(raw.data), isEnd: raw.isEnd);
  }

  Future<({List<Map<String, dynamic>> data, bool isEnd})> _topListDetailRaw(
    MediaItem topListItem, {
    int page = 1,
  }) async {
    if (isPm) {
      final result = await invoke('getTopListDetail', [
        {'topList': mediaItemToPlugin(topListItem), 'page': page},
      ], timeout: const Duration(seconds: 45));
      return _pmPage(result);
    }
    final result = await invoke('getTopListDetail', [
      mediaItemToPlugin(topListItem),
      page,
    ], timeout: const Duration(seconds: 45));
    return _pageResult(result, dataKey: 'musicList', altKeys: ['data']);
  }

  /// 推荐歌单标签列表（已展平，每个 tag 带 `_group` 表示所属分组）。
  ///
  /// MusicFree 的返回是 `{pinned?: ITag[], data?: [{title, data: ITag[]}]}`：
  /// `pinned` 是置顶标签，`data` 里是**分组**（组内才是标签）。早期实现直接把
  /// `data` 当成标签列表，导致每个"标签"其实是一个分组对象（没有 `id`），
  /// 点任何标签都回退到插件的默认分类。
  ///
  /// 这里同时兼容三种形态：官方结构、平铺的 `{data: [tag]}`、裸数组。
  Future<List<MediaItem>> getRecommendSheetTags() async {
    try {
      final List<Map<String, dynamic>> tags;
      if (isPm) {
        final result = await invoke('getRecommendSheetTags', [
          const <String, dynamic>{},
        ], timeout: const Duration(seconds: 30));
        tags = _flattenPmSheetTags(result);
      } else {
        final result = await invoke(
          'getRecommendSheetTags',
          [],
          timeout: const Duration(seconds: 30),
        );
        tags = _flattenSheetTags(result);
      }
      return [for (final tag in tags) sheetTagFromPlugin(tag, origin: _origin)];
    } catch (e) {
      // 插件未实现：静默返回空；运行时已死则上抛以便重建。
      if (_isFatalRuntimeError(e)) rethrow;
    }
    return const [];
  }

  /// PM：`{pinned: Tag[], groups: [{title, tags: Tag[]}]}` → 带 `_group` 的平铺列表。
  static List<Map<String, dynamic>> _flattenPmSheetTags(dynamic result) {
    if (result is! Map) return _flattenSheetTags(result);
    final tags = <Map<String, dynamic>>[];
    void addTag(dynamic raw, String group) {
      if (raw is! Map) return;
      final tag = raw.cast<String, dynamic>();
      final id = tag['id'];
      if (id == null || '$id'.trim().isEmpty) return;
      tags.add({...tag, '_group': group});
    }

    final pinned = result['pinned'];
    if (pinned is List) {
      for (final t in pinned) {
        addTag(t, '推荐');
      }
    }
    final groups = result['groups'];
    if (groups is List) {
      for (final g in groups) {
        if (g is! Map) continue;
        final title = '${g['title'] ?? ''}'.trim();
        final list = g['tags'];
        if (list is List) {
          for (final t in list) {
            addTag(t, title);
          }
        }
      }
    }
    final seen = <String>{};
    return [
      for (final tag in tags)
        if (seen.add('${tag['id']}')) tag,
    ];
  }

  /// 把各种标签返回结构统一成「标签列表 + `_group` 分组名」。
  static List<Map<String, dynamic>> _flattenSheetTags(dynamic result) {
    final tags = <Map<String, dynamic>>[];

    void addTag(dynamic raw, String group) {
      if (raw is! Map) return;
      final tag = raw.cast<String, dynamic>();
      // 没有 id 的条目无法用于查询，丢弃以免点了没反应。
      final id = tag['id'];
      if (id == null || '$id'.trim().isEmpty) return;
      tags.add({...tag, '_group': group});
    }

    void addGroup(dynamic raw, String defaultTitle) {
      if (raw is List) {
        for (final t in raw) {
          addTag(t, defaultTitle);
        }
        return;
      }
      if (raw is! Map) return;
      final map = raw.cast<String, dynamic>();
      final list = map['data'];
      if (list is List) {
        // 分组形态：{title, data: [tag]}。
        final title = '${map['title'] ?? ''}'.trim();
        for (final t in list) {
          addTag(t, title.isEmpty ? defaultTitle : title);
        }
      } else if (map.containsKey('id')) {
        // 平铺形态：本身就是标签。
        addTag(map, defaultTitle);
      }
    }

    const pinnedGroup = '推荐';
    if (result is List) {
      for (final item in result) {
        addGroup(item, '');
      }
    } else if (result is Map) {
      final map = result.cast<String, dynamic>();
      final pinned = map['pinned'];
      if (pinned is List) {
        for (final t in pinned) {
          addTag(t, pinnedGroup);
        }
      }
      final data = map['data'];
      if (data is List) {
        for (final item in data) {
          addGroup(item, '');
        }
      }
    }

    // 去重：同一 id 只保留第一次出现（pinned 优先）。
    final seen = <String>{};
    return [
      for (final tag in tags)
        if (seen.add('${tag['id']}')) tag,
    ];
  }

  /// 按标签分页获取推荐歌单（tag 为 getRecommendSheetTags 返回的条目）。
  Future<({List<MediaItem> data, bool isEnd})> getRecommendSheetsByTag(
    MediaItem tag, {
    int page = 1,
  }) async {
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('getRecommendSheetsByTag', [
        {'tag': mediaItemToPlugin(tag), 'page': page},
      ], timeout: const Duration(seconds: 45));
      raw = _pmPage(result);
    } else {
      final result = await invoke('getRecommendSheetsByTag', [
        mediaItemToPlugin(tag),
        page,
      ], timeout: const Duration(seconds: 45));
      raw = _pageResult(result, dataKey: 'data');
    }
    return (data: _sheets(raw.data), isEnd: raw.isEnd);
  }

  /// 歌单详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> getMusicSheetInfo(
    MediaItem sheetItem, {
    int page = 1,
  }) async {
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('getMusicSheetInfo', [
        {'sheet': mediaItemToPlugin(sheetItem), 'page': page},
      ], timeout: const Duration(seconds: 60));
      raw = _pmPage(result);
    } else {
      final result = await invoke('getMusicSheetInfo', [
        mediaItemToPlugin(sheetItem),
        page,
      ], timeout: const Duration(seconds: 60));
      raw = _pageResult(result, dataKey: 'musicList', altKeys: const ['data']);
    }
    return (data: _tracks(raw.data), isEnd: raw.isEnd);
  }

  /// 歌手作品：`type` 为 `music`（单曲）或 `album`（专辑）。
  Future<({List<Object> data, bool isEnd})> getArtistWorks(
    MediaItem artistItem, {
    int page = 1,
    String type = 'music',
  }) async {
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('getArtistWorks', [
        {'artist': mediaItemToPlugin(artistItem), 'page': page, 'type': type},
      ], timeout: const Duration(seconds: 45));
      raw = _pmPage(result);
    } else {
      final result = await invoke('getArtistWorks', [
        mediaItemToPlugin(artistItem),
        page,
        type,
      ], timeout: const Duration(seconds: 45));
      raw = _pageResult(
        result,
        dataKey: 'data',
        altKeys: const ['musicList', 'albumList'],
      );
    }
    return (data: _toHostItems(raw.data, type), isEnd: raw.isEnd);
  }

  /// 专辑详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> getAlbumInfo(
    MediaItem albumItem, {
    int page = 1,
  }) async {
    final ({List<Map<String, dynamic>> data, bool isEnd}) raw;
    if (isPm) {
      final result = await invoke('getAlbumInfo', [
        {'album': mediaItemToPlugin(albumItem), 'page': page},
      ], timeout: const Duration(seconds: 45));
      raw = _pmPage(result);
    } else {
      final result = await invoke('getAlbumInfo', [
        mediaItemToPlugin(albumItem),
        page,
      ], timeout: const Duration(seconds: 45));
      raw = _pageResult(result, dataKey: 'musicList', altKeys: const ['data']);
    }
    return (data: _tracks(raw.data), isEnd: raw.isEnd);
  }

  List<Map<String, dynamic>> _maps(List list) =>
      list.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();

  /// 兼容插件返回 `{isEnd, data/musicList}` 与直接返回数组两种形态。
  ({List<Map<String, dynamic>> data, bool isEnd}) _pageResult(
    dynamic result, {
    required String dataKey,
    List<String> altKeys = const [],
  }) {
    if (result is List) {
      return (data: _maps(result), isEnd: true);
    }
    if (result is Map) {
      dynamic list = result[dataKey];
      for (final key in altKeys) {
        if (list is List) break;
        list = result[key];
      }
      final isEnd = result['isEnd'];
      // 与 MusicFree 同构：只有显式 false 才算「还有下一页」。
      return (
        data: list is List ? _maps(list) : const <Map<String, dynamic>>[],
        isEnd: isEnd != false,
      );
    }
    return (data: const <Map<String, dynamic>>[], isEnd: true);
  }

  /// 直接触发 LX 脚本的 request 处理器（歌词等其它 action）。
  ///
  /// 仅 LX 兼容插件可用；自有格式插件没有 request 处理器，调用会抛错。
  Future<dynamic> lxRequest({
    required String source,
    required String action,
    required Map<String, dynamic> info,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (_disposed) throw StateError('插件运行时已关闭');
    if (!initialized) throw StateError('该插件不是 LX 音源脚本，未初始化');
    final result = await _host.call('lxRequest', [
      source,
      action,
      info,
      timeout.inMilliseconds,
    ], timeout: timeout + const Duration(seconds: 5));
    _notifyActivity();
    return result;
  }

  /// 释放运行时（结束 worker Isolate）。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    // 主动释放不算「致命关闭」：清掉回调，避免 close 触发 provider 重建。
    onFatalClose = null;
    AppLogger.instance.info(
      LogModule.plugin,
      '插件运行时已释放',
      fields: {'id': pluginId},
    );
    await _host.close();
  }
}

/// 媒体库只读能力（PM 2.1.0 `library` 组）的宿主侧包装。
///
/// 独立成 extension 是为了不把主运行时类继续撑大；所有方法都只对 PM 插件
/// 有意义，非 PM 插件调用会抛 [UnsupportedError]。
extension PomeloPluginLibraryMethods on PomeloPluginRuntime {
  /// 发现媒体库根（同时充当连通性/凭据检查）。
  Future<List<Map<String, dynamic>>> getLibraryRoots() async {
    if (!isPm) throw UnsupportedError('只有 PM 插件支持 library 能力');
    final result = await invoke('getLibraryRoots', [
      <String, dynamic>{},
    ], timeout: const Duration(seconds: 30));
    return _libraryMaps(result);
  }

  /// 分页拉取媒体库曲目。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> getLibraryTracks({
    String? rootId,
    int page = 1,
    int? since,
  }) async {
    if (!isPm) throw UnsupportedError('只有 PM 插件支持 library 能力');
    final result = await invoke('getLibraryTracks', [
      <String, dynamic>{
        if (rootId != null && rootId.isNotEmpty) 'rootId': rootId,
        'page': page,
        'since': ?since,
      },
    ], timeout: const Duration(seconds: 60));
    return _libraryPage(result);
  }

  /// 获取专辑封面地址（带鉴权头/过期时间）；取不到返回 null。
  Future<MediaSource?> getLibraryAlbumArtwork(String albumId) async {
    if (!isPm) throw UnsupportedError('只有 PM 插件支持 library 能力');
    if (albumId.trim().isEmpty) return null;
    final result = await invoke('getLibraryAlbumArtwork', [
      <String, dynamic>{'albumId': albumId},
    ], timeout: const Duration(seconds: 30));
    return mediaSourceFromPlugin(result);
  }

  /// 拉取服务器歌单摘要（只读）。
  Future<List<Map<String, dynamic>>> getLibraryPlaylists() async {
    if (!isPm) throw UnsupportedError('只有 PM 插件支持 library 能力');
    final result = await invoke('getLibraryPlaylists', [
      <String, dynamic>{},
    ], timeout: const Duration(seconds: 30));
    return _libraryMaps(result);
  }

  /// 拉取服务器歌单曲目（只读）。
  Future<({List<Map<String, dynamic>> data, bool isEnd})> getLibraryPlaylist(
    String playlistId, {
    int page = 1,
  }) async {
    if (!isPm) throw UnsupportedError('只有 PM 插件支持 library 能力');
    final result = await invoke('getLibraryPlaylist', [
      <String, dynamic>{'playlistId': playlistId, 'page': page},
    ], timeout: const Duration(seconds: 60));
    return _libraryPage(result);
  }
}

List<Map<String, dynamic>> _libraryMaps(dynamic result) {
  if (result is List) {
    return [
      for (final item in result)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }
  if (result is Map && result['items'] is List) {
    return _libraryMaps(result['items']);
  }
  return const <Map<String, dynamic>>[];
}

({List<Map<String, dynamic>> data, bool isEnd}) _libraryPage(dynamic result) {
  if (result is Map) {
    final items = result['items'];
    return (
      data: items is List
          ? _libraryMaps(items)
          : const <Map<String, dynamic>>[],
      isEnd: result['hasMore'] != true,
    );
  }
  if (result is List) {
    return (data: _libraryMaps(result), isEnd: true);
  }
  return (data: const <Map<String, dynamic>>[], isEnd: true);
}
