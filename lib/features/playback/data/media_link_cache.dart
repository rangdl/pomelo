/// 播放链接缓存：内存 + 磁盘。
///
/// 从 `media_proxy_server.dart` 拆出：链接缓存只负责「记住取链结果」，
/// 与 HTTP 服务、音频/封面落盘没有耦合。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';

/// 一条已解析出的远端播放地址（带防盗链请求头）。
class CachedMediaLink {
  const CachedMediaLink({
    required this.url,
    this.headers,
    required this.savedAt,
    this.expiresAt,
  });

  final String url;
  final Map<String, String>? headers;
  final DateTime savedAt;

  /// 链接过期时间（Unix 毫秒）；为 null 表示上游未声明过期。
  final int? expiresAt;

  /// 是否已过期（`expiresAt` 非空且已到或超过当前时间）。
  bool isExpired([int? nowMs]) {
    final exp = expiresAt;
    if (exp == null) return false;
    return (nowMs ?? DateTime.now().millisecondsSinceEpoch) >= exp;
  }
}

/// 播放链接缓存端口。
///
/// 编排层、取链服务与本地代理通过这个接口读写链接缓存，由装配层注入具体
/// 实现，不再各自直接读取全局单例 [MediaLinkCache.instance]。
abstract interface class MediaLinkStore {
  /// 读取链接；命中但已过期时返回 null。
  CachedMediaLink? get(String key);

  /// 写入一条链接。
  void put(
    String key,
    String url,
    Map<String, String>? headers, {
    int? expiresAt,
  });

  /// 淘汰单条链接。
  void remove(String key);

  /// 立即落盘。
  Future<void> flushNow();
}

/// 播放链接缓存（内存 + 磁盘）。
///
/// **不设过期时间**：音源返回的地址虽然带签名会失效，但本地代理每次播放都会
/// 真正去请求一次；请求失败（401/403/404/410 或超时）才判定「链接过期」并
/// 重新取链。这样正常重播完全不碰音源接口，失效时也能立刻发现而不是干等 TTL。
class MediaLinkCache implements MediaLinkStore {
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
          expiresAt: value['expiresAt'] is num
              ? (value['expiresAt'] as num).round()
              : int.tryParse('${value['expiresAt'] ?? ''}'),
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

  /// 读取链接；命中但已过期时顺手淘汰并返回 null。
  @override
  CachedMediaLink? get(String key) {
    final item = _items[key];
    if (item == null) return null;
    if (item.isExpired()) {
      remove(key);
      return null;
    }
    return item;
  }

  @override
  void put(
    String key,
    String url,
    Map<String, String>? headers, {
    int? expiresAt,
  }) {
    _items[key] = CachedMediaLink(
      url: url,
      headers: headers,
      savedAt: DateTime.now(),
      expiresAt: expiresAt,
    );
    _dirty = true;
    _writeTimer?.cancel();
    _writeTimer = Timer(const Duration(seconds: 2), _flush);
  }

  int get count => _items.length;

  /// 淘汰单条链接（播放失败时调用，避免反复命中同一个失效地址）。
  @override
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
  @override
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
            if (entry.value.expiresAt != null)
              'expiresAt': entry.value.expiresAt,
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
