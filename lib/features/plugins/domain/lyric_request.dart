/// 歌词请求的去重、负缓存与重试。
///
/// 现状：每次切歌直接调插件，同一首歌来回切会重复请求；「确认无歌词」
/// 也不缓存，每次都要重新问一遍。
///
/// 三个组件各管一件事：
/// - [LyricRequestDeduplicator]：相同请求共享同一个 Future；
/// - [LyricNotFoundCache]：只缓存「已确认无歌词」，TTL 短、容量小；
/// - [LyricRetryPolicy]：按失败类型分级退避。
///
/// 纯逻辑，不碰 provider、不碰网络，便于单测。
library;

import 'dart:async';

import '../../../shared/models/lyric_doc.dart';

/// 相同请求共享同一个 Future。
///
/// 为什么值得：歌词接口普遍限流，来回切歌时用户很容易在几秒内对同一首
/// 发起多次请求。共享后只发一次，其余等同一个结果。
class LyricRequestDeduplicator {
  final Map<String, Future<LyricDoc?>> _inFlight = {};

  /// 正在进行中的请求数（测试用）。
  int get inFlightCount => _inFlight.length;

  /// 执行 [load]，相同 [key] 的并发调用共享同一次执行。
  ///
  /// [load] 抛出的异常会原样传给所有等待者；请求结束后自动清理，
  /// 失败不缓存（否则一次网络抖动会让这首歌永远取不到歌词）。
  Future<LyricDoc?> run(String key, Future<LyricDoc?> Function() load) {
    final existing = _inFlight[key];
    if (existing != null) return existing;
    // 注意：`whenComplete` 的回调**不能**返回被移除的那个 Future——
    // `Map.remove` 返回 Future 本身，`whenComplete` 会把它当成「还要再等
    // 这个 Future」，于是这个 Future 等自己，永远不完成。
    //
    // 另外 `whenComplete` 会把原始错误再抛一次，而它返回的 Future 没人接，
    // 失败时就成了未处理的异步异常。这里用 `then` 的 onError 分支清理，
    // 原错误仍由返回给调用方的 [future] 传递。
    final future = load();
    _inFlight[key] = future;
    void cleanup() {
      if (identical(_inFlight[key], future)) _inFlight.remove(key);
    }

    future.then<void>((_) => cleanup(), onError: (Object _) => cleanup());
    return future;
  }
}

/// 歌词正向缓存：有歌词时长期保留，带容量上限并按最近使用淘汰。
///
/// 上限防止长时间使用后无限增长（每首歌一条 LyricDoc，含原文/翻译/逐字）。
class LyricDocCache {
  LyricDocCache({this.capacity = 64});

  final int capacity;

  /// 键 → 歌词；用 LinkedHashMap 的插入顺序近似 LRU（命中的条目移到末尾）。
  final Map<String, LyricDoc> _entries = {};

  LyricDoc? get(String key) {
    final doc = _entries.remove(key);
    if (doc == null) return null;
    _entries[key] = doc;
    return doc;
  }

  void put(String key, LyricDoc doc) {
    _entries.remove(key);
    _entries[key] = doc;
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
  }

  int get length => _entries.length;

  void clear() => _entries.clear();
}

/// 「已确认无歌词」的短时缓存。
///
/// 只缓存**确定没有**的结果（插件正常返回但内容为空），不缓存失败——
/// 失败可能是网络抖动，缓存住会让用户以为这首歌就是没有歌词。
///
/// TTL 取 5 分钟：太短等于没缓存，太长会让用户「刚上传歌词却看不到」。
class LyricNotFoundCache {
  LyricNotFoundCache({
    this.ttl = const Duration(minutes: 5),
    this.capacity = 16,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration ttl;
  final int capacity;
  final DateTime Function() _clock;

  /// 键 → 记录时间。用 LinkedHashMap 的插入顺序做 LRU 的近似。
  final Map<String, DateTime> _entries = {};

  /// 是否已确认这首歌没有歌词（且未过期）。
  bool isMissing(String key) {
    final at = _entries[key];
    if (at == null) return false;
    if (_clock().difference(at) >= ttl) {
      _entries.remove(key);
      return false;
    }
    return true;
  }

  /// 记录「这首歌没有歌词」。
  void markMissing(String key) {
    // 重新插入到末尾，保持「最近用过的在最后」。
    _entries.remove(key);
    _entries[key] = _clock();
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
  }

  /// 有歌词了：清掉负缓存。
  void markFound(String key) => _entries.remove(key);

  void clear() => _entries.clear();

  int get length => _entries.length;
}

/// 歌词请求失败后的重试策略。
///
/// 与播放失败一样按类型分级：网络类可以重试，鉴权/不支持类重试无意义。
class LyricRetryPolicy {
  const LyricRetryPolicy({
    this.maxAttempts = 2,
    this.baseDelay = const Duration(milliseconds: 400),
  });

  /// 含首次在内的最大尝试次数。
  final int maxAttempts;

  /// 第一次重试前的等待；之后按指数退避。
  final Duration baseDelay;

  /// 第 [attempt] 次（0 起）失败后应等待多久；null 表示不再重试。
  Duration? delayAfter(int attempt) {
    if (attempt + 1 >= maxAttempts) return null;
    return baseDelay * (1 << attempt);
  }

  /// 这个错误是否值得重试。
  ///
  /// 只认「像网络问题」的文本：鉴权、不支持、格式错误重试多少次都一样。
  static bool isRetryable(Object? error) {
    if (error == null) return false;
    final text = error.toString().toLowerCase();
    if (text.contains('auth') ||
        text.contains('登录') ||
        text.contains('unsupported') ||
        text.contains('不支持') ||
        text.contains('formatexception')) {
      return false;
    }
    return text.contains('timeout') ||
        text.contains('timed out') ||
        text.contains('socket') ||
        text.contains('network') ||
        text.contains('connection') ||
        text.contains('failed host lookup');
  }
}
