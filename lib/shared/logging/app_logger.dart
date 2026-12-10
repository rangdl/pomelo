import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'log_record.dart';
import 'log_sanitizer.dart';

export 'log_record.dart';
export 'log_sanitizer.dart';

/// 应用运行日志：把错误与关键事件结构化落盘，出问题时能快速定位方向。
///
/// 设计要点（相比旧版的改动）：
/// - **结构化**：每条日志由「模块 + 级别 + 消息 + 键值字段 + 链路 id」组成，
///   而不是一句自然语言。字段是定位的关键（哪个 host、哪首歌、哪个插件）。
/// - **级别**：debug 只在开发构建落盘，默认落 info 及以上，日志量降一个量级。
/// - **链路**：[LogScope] 给一次用户操作分配 trace id，链路上的日志都带上，
///   日志页可按 trace 过滤出一整条「点击 → 取链 → 兜底 → 播放」。
/// - **聚合**：同一键在时间窗内合并成 `×N`，避免一条错误刷屏淹掉其它信息。
/// - **健壮**：写入串行 + flush，日志自身出错不影响主流程。
class AppLogger {
  AppLogger._();

  static final AppLogger instance = AppLogger._();

  /// 单个日志文件大小上限（4MB，结构化后单行更长）。
  static const int maxBytes = 4 * 1024 * 1024;

  /// 连同当前文件最多保留的文件数。
  static const int maxFiles = 5;

  /// 单条堆栈最多记录的长度，避免一条异常写爆日志。
  static const int maxStackChars = 4000;

  Directory? _dir;
  File? _file;
  int _written = 0;
  Future<void> _queue = Future<void>.value();
  bool _installed = false;

  /// 低于该级别不落盘。Release 默认 info，Debug 默认 debug。
  LogLevel minLevel = kDebugMode ? LogLevel.debug : LogLevel.info;

  /// 是否对落盘 / 导出的日志做脱敏。
  ///
  /// **Debug 构建关闭**：开发时就是要看完整 URL 排查签名与重定向；
  /// 而且 debug 日志不外发。Release / Profile 一律开启——日志会经
  /// 「导出」被分享出去，播放地址里带着 CDN 签名与时效参数。
  ///
  /// 保留成可写字段（而不是直接读 [kReleaseMode]），是为了让测试能验证
  /// 「开启后确实抹掉」与「关闭后原样保留」两条路径。
  bool sanitize = !kDebugMode;

  /// 运行期环境快照：导出日志时附带，用户报问题时不用再追问版本。
  final Map<String, String> _environment = {};

  final Random _random = Random();
  int _traceSeq = 0;

  Directory? get directory => _dir;

  /// 内存里保留的最近日志（供日志页实时展示，含聚合计数）。
  static const int _maxMemoryRecords = 2000;
  final List<LogRecord> _memory = [];

  /// 环形缓冲的「有效起点」：`_memory[_head..]` 才是仍在窗口内的记录。
  /// 淘汰只推进 `_head`（O(1)），积累到 2×max 时再一次性压缩，避免每条淘汰
  /// 都对整个索引做一次 O(n) 修正。
  int _head = 0;
  final Map<String, int> _memoryIndex = {};

  /// 日志新增回调（日志页订阅后可直接刷新，不必重新读盘）。
  void Function()? onAppended;

  /// 初始化日志目录并挂接全局错误采集，越早调用越好。
  Future<void> init() async {
    // 即使日志目录不可用，也要先接管全局错误，至少能看到控制台信息。
    installErrorHandlers();
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}${Platform.pathSeparator}logs');
      await dir.create(recursive: true);
      _dir = dir;
      final file = File('${dir.path}${Platform.pathSeparator}app.log');
      _file = file;
      _written = await file.exists() ? await file.length() : 0;
      await _rotate(incoming: 0);
      info(
        LogModule.app,
        '日志已启动',
        fields: {
          'level': minLevel.code,
          'os': Platform.operatingSystem,
          'osVersion': elide(Platform.operatingSystemVersion, max: 60),
        },
      );
    } catch (e) {
      // 日志目录不可用时只保留控制台输出。
      debugPrint('[pomelo] 日志初始化失败: $e');
    }
  }

  /// 登记环境信息（版本号、插件数等），导出时附带。
  void setEnvironment(Map<String, String> values) =>
      _environment.addAll(values);

  /// 挂接 Flutter / 平台 / debugPrint 三类错误来源。
  ///
  /// debugPrint 桥接后，代码里已有的 `debugPrint('[pomelo] …失败')` 分支
  /// 无需逐处修改即可进入日志文件。
  void installErrorHandlers() {
    if (_installed) return;
    _installed = true;

    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      error(
        LogModule.ui,
        '界面渲染异常',
        fields: {
          'kind': describeError(details.exception),
          'where': elide('${details.context ?? details.library ?? ''}'),
        },
        exception: details.exception,
        stack: details.stack,
      );
    };

    PlatformDispatcher.instance.onError = (exception, stack) {
      error(
        LogModule.app,
        '未捕获异常',
        fields: {'kind': describeError(exception)},
        exception: exception,
        stack: stack,
      );
      // 已记录，吞掉异常避免桌面端直接退出。
      return true;
    };

    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      original(message, wrapWidth: wrapWidth);
      if (message == null || message.trim().isEmpty) return;
      // 旧代码的调试输出统一归入 app 模块、debug 级别：
      // 它们不是「事件」，不该抢占默认级别的日志位。
      _append(
        LogRecord(
          time: DateTime.now(),
          level: LogLevel.debug,
          module: LogModule.parse(_guessModule(message)),
          message: message.trim(),
          trace: currentTrace,
        ),
      );
    };
  }

  // ---------------------------------------------------------------------------
  // 链路（trace）
  // ---------------------------------------------------------------------------

  /// 当前链路 id：优先取 zone-local 值（[runWithTrace] 设置），否则回落到
  /// 本实例的「同步当前链路」。
  ///
  /// 单例上的一个字段在并发 async 链路（搜索/取链/歌词交错）下会互相覆盖，
  /// 日志页按 trace 过滤就串了。真正需要并发的链路请用 [runWithTrace]，
  /// 它会 fork 一个带 zone 值的 Zone，链路上的隐式日志各归各的 trace。
  String? get currentTrace =>
      (Zone.current[_traceZoneKey] as String?) ?? _syncTrace;

  /// 同步链路兜底（[beginTrace]/[endTrace] 维护，供未包 zone 的旧调用兼容）。
  String? _syncTrace;

  static const Object _traceZoneKey = #pomeloTrace;

  /// 开启一条新的链路，返回 trace id；同时设为「同步当前链路」，让紧随其后
  /// 的隐式日志带上它（兼容旧的 begin→end 顺序用法）。
  String beginTrace(String scope) {
    _traceSeq = (_traceSeq + 1) & 0xFFFF;
    final id =
        '${scope.substring(0, scope.length.clamp(0, 4))}'
        '${_traceSeq.toRadixString(16)}'
        '${_random.nextInt(0x100).toRadixString(16).padLeft(2, '0')}';
    _syncTrace = id;
    return id;
  }

  void endTrace([String? id]) {
    if (id == null || _syncTrace == id) _syncTrace = null;
  }

  /// 在一条独立链路里运行 [body]，结束后自动收起。
  ///
  /// 与 [beginTrace] 不同，这里用 zone-local 存 trace：并发运行的多条链路
  /// 各拿各的 trace，互不覆盖。
  Future<T> runWithTrace<T>(
    String scope,
    Future<T> Function(String trace) body,
  ) async {
    final trace = _newTraceId(scope);
    return runZoned(() => body(trace), zoneValues: {_traceZoneKey: trace});
  }

  /// 只生成 trace id（不改任何状态），供 [runWithTrace] 使用。
  String _newTraceId(String scope) {
    _traceSeq = (_traceSeq + 1) & 0xFFFF;
    return '${scope.substring(0, scope.length.clamp(0, 4))}'
        '${_traceSeq.toRadixString(16)}'
        '${_random.nextInt(0x100).toRadixString(16).padLeft(2, '0')}';
  }

  /// 根据旧格式的消息猜一个模块，让历史 debugPrint 也能被合理归类。
  String _guessModule(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('封面') || lower.contains('媒体服务')) return 'proxy';
    if (lower.contains('取链') || lower.contains('兜底')) return 'resolve';
    if (lower.contains('插件')) return 'plugin';
    if (lower.contains('歌词')) return 'lyric';
    if (lower.contains('播放') || lower.contains('mpv')) return 'playback';
    return 'app';
  }

  // ---------------------------------------------------------------------------
  // 记录入口
  // ---------------------------------------------------------------------------

  void info(
    LogModule module,
    String message, {
    Map<String, String> fields = const {},
    String? trace,
  }) => _append(
    LogRecord(
      time: DateTime.now(),
      level: LogLevel.info,
      module: module,
      message: message,
      fields: fields,
      trace: trace ?? currentTrace,
    ),
  );

  void warn(
    LogModule module,
    String message, {
    Map<String, String> fields = const {},
    Object? exception,
    StackTrace? stack,
    String? trace,
  }) => _append(
    LogRecord(
      time: DateTime.now(),
      level: LogLevel.warn,
      module: module,
      message: message,
      fields: fields,
      detail: exception?.toString(),
      stack: stack?.toString(),
      trace: trace ?? currentTrace,
    ),
  );

  void error(
    LogModule module,
    String message, {
    Map<String, String> fields = const {},
    Object? exception,
    StackTrace? stack,
    String? trace,
  }) => _append(
    LogRecord(
      time: DateTime.now(),
      level: LogLevel.error,
      module: module,
      message: message,
      fields: fields,
      detail: exception?.toString(),
      stack: stack?.toString(),
      trace: trace ?? currentTrace,
    ),
  );

  void debug(
    LogModule module,
    String message, {
    Map<String, String> fields = const {},
    String? trace,
  }) => _append(
    LogRecord(
      time: DateTime.now(),
      level: LogLevel.debug,
      module: module,
      message: message,
      fields: fields,
      trace: trace ?? currentTrace,
    ),
  );

  void _append(LogRecord record) {
    // 内存缓冲**全量保留**（含 debug）：日志页的级别筛选才有意义——
    // 否则选「全部」也看不到 debug，用户会以为那些模块根本没有日志。
    // 落盘仍按 minLevel 过滤，控制文件增长。
    _remember(record);

    if (record.level.severity < minLevel.severity) return;

    final file = _file;
    if (file == null) return; // 未初始化：控制台已由 debugPrint 输出。

    final buffer = StringBuffer()..write(record.formatLine());
    if (record.detail != null && record.detail != record.message) {
      buffer
        ..write('\n  原因: ')
        ..write(elide(record.detail!.trim(), max: 500));
    }
    if (record.stack != null) {
      final text = record.stack!;
      buffer
        ..write('\n  ')
        ..write(
          text.length > maxStackChars ? text.substring(0, maxStackChars) : text,
        );
    }
    final line = '${buffer.toString().replaceAll('\r\n', '\n')}\n';
    // 脱敏在**写盘这一处**统一做：调用点不用各自记得抹 URL。
    final text = sanitize ? sanitizeLogLine(line) : line;
    final bytes = utf8.encode(text).length;
    _queue = _queue.then((_) => _writeNow(file, text, bytes));
  }

  /// 写入内存环形缓冲；同键合并计数。
  void _remember(LogRecord record) {
    final key = record.groupKey;
    final existing = _memoryIndex[key];
    if (existing != null && existing >= _head && existing < _memory.length) {
      final previous = _memory[existing];
      _memory[existing] = previous.copyWith(repeat: previous.repeat + 1);
    } else {
      _memory.add(record);
      _memoryIndex[key] = _memory.length - 1;
      // 淘汰：只推进 head（O(1)），不再逐键修正全表。
      while (_memory.length - _head > _maxMemoryRecords) {
        final removed = _memory[_head];
        if (_memoryIndex[removed.groupKey] == _head) {
          _memoryIndex.remove(removed.groupKey);
        }
        _head++;
      }
      // 积累到 2×max 时一次性压缩前缀，均摊成本仍为 O(1)。
      if (_head >= _maxMemoryRecords) {
        _compactMemory();
      }
    }
    _scheduleNotify();
  }

  /// 压缩环形缓冲前缀：把 `_memory[_head..]` 搬到列表头并整体修正索引。
  void _compactMemory() {
    if (_head == 0) return;
    final live = _memory.sublist(_head);
    _memory
      ..clear()
      ..addAll(live);
    _head = 0;
    _memoryIndex.clear();
    for (var i = 0; i < _memory.length; i++) {
      _memoryIndex[_memory[i].groupKey] = i;
    }
  }

  Timer? _notifyTimer;

  /// 合并通知日志页刷新：日志密集时（插件刷 debugPrint）每 200ms 最多刷一次，
  /// 避免每条日志都同步触发一次 UI rebuild。
  void _scheduleNotify() {
    if (onAppended == null) return;
    _notifyTimer ??= Timer(const Duration(milliseconds: 200), () {
      _notifyTimer = null;
      onAppended?.call();
    });
  }

  Future<void> _writeNow(File file, String line, int bytes) async {
    try {
      await _rotate(incoming: bytes);
      await file.writeAsString(line, mode: FileMode.append, flush: true);
      _written += bytes;
    } catch (_) {
      // 日志写失败不能影响主流程。
    }
  }

  /// 当前文件放不下时滚动：app.log → app.1.log → …，超出上限的最旧文件删除。
  Future<void> _rotate({required int incoming}) async {
    final dir = _dir;
    final file = _file;
    if (dir == null || file == null) return;
    if (_written + incoming <= maxBytes) return;
    try {
      final oldest = File(
        '${dir.path}${Platform.pathSeparator}${_fileName(maxFiles - 1)}',
      );
      if (await oldest.exists()) await oldest.delete();
      for (var i = maxFiles - 2; i >= 1; i--) {
        final from = File(
          '${dir.path}${Platform.pathSeparator}${_fileName(i)}',
        );
        if (await from.exists()) {
          await from.rename(
            '${dir.path}${Platform.pathSeparator}${_fileName(i + 1)}',
          );
        }
      }
      if (await file.exists()) {
        await file.rename(
          '${dir.path}${Platform.pathSeparator}${_fileName(1)}',
        );
      }
      _written = 0;
    } catch (e) {
      debugPrint('[pomelo] 日志滚动失败: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // 读取与导出
  // ---------------------------------------------------------------------------

  /// 内存中的最近日志（旧 → 新）。日志页优先用它，免去反复读盘。
  List<LogRecord> memoryRecords() => List.unmodifiable(_memory.sublist(_head));

  /// 从磁盘读取最近日志（旧 → 新），用于「内存被清空后仍能看历史」。
  ///
  /// 流式读取（`openRead` + [LineSplitter]）：日志文件可达数 MB，整文件
  /// `readAsString` 会在主 isolate 上一次性解析并卡 UI。这里按行流式处理，
  /// 每个文件只保留末尾需要的行数（滚动缓冲）。
  Future<List<String>> readRecent({int maxLines = 500}) async {
    final dir = _dir;
    if (dir == null) return const [];
    final files = <File>[];
    for (var i = 0; i < maxFiles; i++) {
      final f = File('${dir.path}${Platform.pathSeparator}${_fileName(i)}');
      if (await f.exists()) files.add(f);
    }

    final collected = <String>[];
    for (final file in files) {
      if (collected.length >= maxLines) break;
      final need = maxLines - collected.length;
      try {
        final tail = _TailBuffer(need);
        await for (final line
            in file
                .openRead()
                .transform(utf8.decoder)
                .transform(const LineSplitter())) {
          tail.add(line);
        }
        collected.addAll(tail.newestFirst);
      } catch (_) {
        // 单个文件读失败（被占用等）跳过，其它文件仍可查看。
      }
    }
    return collected.reversed.toList();
  }

  /// 导出日志：附带环境快照与最近内存日志（含聚合计数）。
  ///
  /// 环境快照是关键——用户报「播放不了」时，版本号、系统、插件列表
  /// 往往比日志正文更能说明问题，省去一轮来回询问。
  Future<int> exportTo(File target, {List<String> extra = const []}) async {
    final lines = await readRecent(maxLines: 10000);
    final buffer = StringBuffer()
      ..writeln('Pomelo 运行日志')
      ..writeln('导出时间：${formatLogTime(DateTime.now())}')
      ..writeln('-' * 60)
      ..writeln('【环境】');
    if (_environment.isEmpty) {
      buffer.writeln('  （未采集）');
    } else {
      _environment.forEach((k, v) => buffer.writeln('  $k: $v'));
    }
    if (extra.isNotEmpty) {
      buffer.writeln('【附加信息】');
      for (final line in extra) {
        buffer.writeln('  $line');
      }
    }
    buffer
      ..writeln('-' * 60)
      ..writeln('【日志】')
      ..writeln(lines.join('\n'));
    await target.parent.create(recursive: true);
    // 导出再脱敏一次：磁盘上可能是旧版本（未脱敏）写下的行。
    // 幂等——已脱敏的内容不含 query / 敏感值，再跑一遍不会变化。
    final text = buffer.toString();
    await target.writeAsString(
      sanitize ? sanitizeLogLine(text) : text,
      flush: true,
    );
    return lines.length;
  }

  /// 清空所有日志文件与内存记录。
  Future<void> clear() async {
    _memory.clear();
    _memoryIndex.clear();
    _head = 0;
    _notifyTimer?.cancel();
    _notifyTimer = null;
    final dir = _dir;
    if (dir == null) return;
    _queue = _queue.then((_) async {
      for (var i = 0; i < maxFiles; i++) {
        try {
          final f = File('${dir.path}${Platform.pathSeparator}${_fileName(i)}');
          if (await f.exists()) await f.delete();
        } catch (_) {
          // 单个文件删不掉时忽略，不影响其它文件。
        }
      }
      _written = 0;
    });
    await _queue;
    onAppended?.call();
  }

  String _fileName(int index) => index == 0 ? 'app.log' : 'app.$index.log';
}

/// 固定容量的「末尾 N 行」滚动缓冲。
///
/// 流式读日志时只需保留文件末尾若干行；用环形数组避免每行 O(n) 的删除。
class _TailBuffer {
  _TailBuffer(this.capacity) : _buf = List<String?>.filled(capacity, null);

  final int capacity;
  final List<String?> _buf;
  int _count = 0;

  void add(String line) {
    if (capacity <= 0) return;
    _buf[_count % capacity] = line;
    _count++;
  }

  /// 按时间逆序返回保留的行（新 → 旧），与外层「逐文件从新到旧收集」的
  /// 现有语义一致。
  List<String> get newestFirst {
    final n = _count < capacity ? _count : capacity;
    final out = <String>[];
    for (var i = 0; i < n; i++) {
      // 最新一行在 (_count - 1)，依次向前。
      final idx = (_count - 1 - i) % capacity;
      final v = _buf[idx];
      if (v != null) out.add(v);
    }
    return out;
  }
}
