/// 日志的结构化模型与纯函数工具（不涉及 IO，便于单测）。
///
/// 重构的目标只有一个：**出问题时看一眼就能定位方向**。
/// 为此日志行必须携带三类信息——
///   1. 发生在哪个模块（[LogModule]）；
///   2. 属于哪一次用户操作链路（trace id）；
///   3. 关键事实字段（host / 曲目 / 插件 …），而不是一句自然语言。
library;

/// 日志模块：用来在日志页按模块筛选，也用于定位「该翻哪个文件找代码」。
enum LogModule {
  app('app', '应用'),
  playback('playback', '播放'),
  resolve('resolve', '取链'),
  proxy('proxy', '代理'),
  plugin('plugin', '插件'),
  lyric('lyric', '歌词'),
  ui('ui', '界面'),
  storage('storage', '存储'),
  network('network', '网络');

  const LogModule(this.key, this.label);

  /// 落盘用的短标识。
  final String key;

  /// 日志页展示用的中文名。
  final String label;

  static LogModule parse(String text) {
    final lower = text.toLowerCase();
    for (final m in LogModule.values) {
      if (m.key == lower) return m;
    }
    // 兼容旧日志里形如 `plugin/xxx` 的 tag。
    for (final m in LogModule.values) {
      if (lower.startsWith(m.key)) return m;
    }
    return LogModule.app;
  }
}

/// 日志级别。只有 [error]、[warn]、[info] 默认落盘，[debug] 仅在开发构建。
enum LogLevel {
  debug('D', 0),
  info('I', 1),
  warn('W', 2),
  error('E', 3);

  const LogLevel(this.code, this.severity);

  final String code;
  final int severity;

  static LogLevel parse(String code) => switch (code) {
    'E' => LogLevel.error,
    'W' => LogLevel.warn,
    'D' => LogLevel.debug,
    _ => LogLevel.info,
  };
}

/// 一条结构化日志。
class LogRecord {
  const LogRecord({
    required this.time,
    required this.level,
    required this.module,
    required this.message,
    this.trace,
    this.fields = const {},
    this.detail,
    this.stack,
    this.repeat = 1,
  });

  final DateTime time;
  final LogLevel level;
  final LogModule module;

  /// 一句话描述发生了什么（不含易变字段，方便聚合）。
  final String message;

  /// 本次操作链路的短 id；没有上下文时为 null。
  final String? trace;

  /// 关键事实字段（host / track / plugin …）。顺序稳定，便于扫读。
  final Map<String, String> fields;

  /// 异常原文等次要细节（不是聚合键）。
  final String? detail;

  /// 堆栈（仅错误）。
  final String? stack;

  /// 被合并的相同日志条数（1 表示未合并）。
  final int repeat;

  LogRecord copyWith({int? repeat}) => LogRecord(
    time: time,
    level: level,
    module: module,
    message: message,
    trace: trace,
    fields: fields,
    detail: detail,
    stack: stack,
    repeat: repeat ?? this.repeat,
  );

  /// 聚合键：同一时间窗内这几项相同就合并成一条。
  ///
  /// 刻意**不含**时间与 detail：封面连续失败几十次时，正是靠合并成
  /// 一行 `×37` 才不至于把其它日志淹掉。
  String get groupKey {
    final fieldPart = fields.entries
        .map((e) => '${e.key}=${e.value}')
        .join('&');
    return '${level.code}|${module.key}|$trace|$message|$fieldPart';
  }

  /// 单行渲染：`2026-11-29 21:25:12.371 [W] proxy 封面下载失败 host=… ×37`
  String formatLine() {
    final buffer = StringBuffer()
      ..write(formatLogTime(time))
      ..write(' [${level.code}] ')
      ..write(module.key);
    if (trace != null && trace!.isNotEmpty) buffer.write(' trace=$trace');
    buffer.write(' $message');
    if (fields.isNotEmpty) {
      final fieldPart = fields.entries
          .map((e) => '${e.key}=${e.value}')
          .join(' ');
      buffer.write(' $fieldPart');
    }
    if (repeat > 1) buffer.write(' ×$repeat');
    return buffer.toString();
  }
}

/// 统一的时间格式（精确到毫秒，便于对齐相邻事件）。
String formatLogTime(DateTime time) {
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}:${two(time.second)}.'
      '${three(time.millisecond)}';
}

/// 把异常归类成一句能直接判断方向的短句。
///
/// 原始 `toString()` 往往长达数行且夹杂平台实现细节，用户看不懂、
/// 自己回看时也要读半天。归类后日志页一眼就能看出「是证书问题还是网络问题」。
String describeError(Object? error) {
  if (error == null) return '未知错误';
  final text = error.toString();
  final lower = text.toLowerCase();
  if (lower.contains('certificate_verify_failed') ||
      lower.contains('handshakeexception') ||
      lower.contains('handshake error')) {
    return 'TLS证书校验失败';
  }
  if (lower.contains('timed out') || lower.contains('timeoutexception')) {
    return '超时';
  }
  if (lower.contains('socketexception') ||
      lower.contains('connection refused') ||
      lower.contains('network is unreachable') ||
      lower.contains('failed host lookup')) {
    return '网络连接失败';
  }
  if (lower.contains('formatexception') ||
      lower.contains('invalid argument') ||
      lower.contains('无可用')) {
    return '参数/格式错误';
  }
  if (lower.contains('out of memory')) return '内存不足';
  if (lower.contains('cannot open file') ||
      lower.contains('too many open files')) {
    return '文件句柄/打开失败';
  }
  return error.runtimeType.toString();
}

/// 截断过长的文本（URL 等），保留能定位的部分。
String elide(String value, {int max = 120}) =>
    value.length <= max ? value : '${value.substring(0, max)}…';

/// 从 URL 里取主机名；解析失败时原样返回。
String hostOf(String url) {
  final uri = Uri.tryParse(url);
  return uri != null && uri.host.isNotEmpty ? uri.host : elide(url, max: 60);
}

/// 聚合统计：把同一 [LogRecord.groupKey] 的日志合并计数。
///
/// 单独的类便于单测——「刷屏合并」是这次重构最核心的可见收益，
/// 必须有测试盯住。
class LogAggregator {
  LogAggregator({this.window = const Duration(seconds: 60)});

  /// 同一键在多久内合并。
  final Duration window;

  final Map<String, LogRecord> _last = {};

  /// 输入一条，返回「输出到界面」的日志。
  ///
  /// - 与上一条同键且未超窗：不输出新行，只把已输出那条的计数 +1
  ///   （返回 null，由调用方更新界面上的计数）。
  /// - 否则输出本条。
  ({LogRecord? emit, LogRecord? bump}) add(LogRecord record) {
    final key = record.groupKey;
    final previous = _last[key];
    if (previous != null &&
        record.time.difference(previous.time) <= window) {
      final bumped = previous.copyWith(repeat: previous.repeat + 1);
      _last[key] = bumped;
      return (emit: null, bump: bumped);
    }
    _last[key] = record;
    return (emit: record, bump: null);
  }

  void reset() => _last.clear();
}
