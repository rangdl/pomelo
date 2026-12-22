import '../../../shared/logging/app_logger.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, gzip, zlib;
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:quickjs_engine/extensions/xhr.dart';
import 'package:quickjs_engine/quickjs_engine.dart';

import 'lx_compat.dart';
import 'musicfree_compat.dart';
import 'plugin_call_exception.dart';
import 'plugin_storage.dart';

export 'plugin_call_exception.dart';
import 'pm_compat.dart';

/// 插件 worker 进程内运行的 JS 引擎句柄（主 isolate 侧）。
///
/// 每个插件跑在独立 Isolate 里：插件脚本死循环/疯狂递归只会卡住该 Isolate，
/// UI isolate 依然流畅；超时后直接 kill 掉 Isolate 即可彻底止损。
class PluginHost {
  PluginHost._(this._isolate, this._commands, this._inbox);

  /// dispose 握手的保留请求 id（与正常调用 id 从 1 起递增永不冲突）。
  static const int _disposeAckId = -1;

  final Isolate _isolate;
  final SendPort _commands;
  final ReceivePort _inbox;

  final Map<int, Completer<dynamic>> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  /// dispose 握手用的 Completer（worker 释放完 native 内存后 complete）。
  Completer<void>? _disposeAck;

  /// 运行时已关闭（正常 dispose 或异常退出/超时）时的回调；上层据此决定
  /// 是否重建实例。区分「主动 dispose」由上层自己判断（它先置 disposed）。
  void Function()? onClosed;

  /// 插件日志回调（`[plugin]` / `[lx]`）。[level] 为 `info/warn/error`。
  void Function(String tag, String message, {String level})? onLog;

  /// 启动 worker 并完成握手。
  static Future<PluginHost> spawn({
    required String fetchPolyfill,
    // 默认值与 PomeloPluginRuntime.create 一致：-1 = 按当前线程实际可用栈
    // 自动推导预算（安全由 quickjs.c 的 update_stack_limit 钳制兜底）。
    int stackSize = -1,
    int? memoryLimit,
    String appVersion = '',
    String os = 'android',
    String storageDir = '',
    String storageOwnerId = '',
  }) async {
    final inbox = ReceivePort();
    final ready = Completer<SendPort>();
    PluginHost? host;

    void handleMessage(dynamic message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      // isolate 的未捕获异常/退出会以 [error, stackTrace] 或 null 发到错误监听端口。
      // 启动失败（如原生库缺失）必须立刻失败，否则调用方只能干等到超时。
      if (message is List && message.isNotEmpty) {
        final error = StateError('插件运行时异常: ${message.first}');
        if (!ready.isCompleted) {
          ready.completeError(error);
        } else {
          host?._failAll(error);
        }
        return;
      }
      if (message == null) {
        if (!ready.isCompleted) {
          ready.completeError(StateError('插件运行时启动失败'));
        } else {
          host?._failAll(StateError('插件运行时已退出'));
        }
        return;
      }
      if (message is! Map) return;
      final map = message.cast<dynamic, dynamic>();
      if (map['type'] == 'log') {
        final level = map['level'] is String ? map['level'] as String : 'info';
        host?.onLog?.call('${map['tag']}', '${map['message']}', level: level);
        return;
      }
      final id = map['id'];
      if (id is! int) return;
      // dispose 握手回执（保留 id -1）：worker 已释放 native 内存，唤醒 close()。
      if (id == _disposeAckId) {
        final ack = host?._disposeAck;
        if (ack != null && !ack.isCompleted) ack.complete();
        return;
      }
      final completer = host?._pending.remove(id);
      if (completer == null || completer.isCompleted) return;
      if (map['ok'] == true) {
        completer.complete(map['data']);
      } else if (map['code'] != null) {
        completer.completeError(
          PluginCallException(
            '${map['error']}',
            code: '${map['code']}',
            retryable: map['retryable'] == true,
          ),
        );
      } else {
        completer.completeError(StateError('${map['error']}'));
      }
    }

    final isolate = await Isolate.spawn(
      pluginWorkerMain,
      <String, dynamic>{
        'reply': inbox.sendPort,
        'fetchPolyfill': fetchPolyfill,
        'stackSize': stackSize,
        'memoryLimit': memoryLimit,
        'appVersion': appVersion,
        'os': os,
        'storageDir': storageDir,
        'storageOwnerId': storageOwnerId,
      },
      debugName: 'pomelo-plugin',
      errorsAreFatal: true,
    );

    inbox.listen(handleMessage);
    isolate.addErrorListener(inbox.sendPort);
    isolate.addOnExitListener(inbox.sendPort);

    final SendPort commands;
    try {
      commands = await ready.future.timeout(const Duration(seconds: 30));
    } catch (_) {
      // 握手失败：回收端口与 isolate，避免泄漏。
      inbox.close();
      isolate.kill(priority: Isolate.immediate);
      rethrow;
    }
    host = PluginHost._(isolate, commands, inbox);
    return host;
  }

  bool get closed => _closed;

  /// 让所有在途调用立即失败（isolate 异常退出时调用）。
  ///
  /// 必须连同端口一起回收：`_closed` 置真后 [close] 会直接返回，若这里不关
  /// `_inbox`、不 kill isolate，ReceivePort 与其监听器就再没有释放的机会，
  /// 插件每崩溃/超时一次就泄漏一个端口。
  void _failAll(Object error) {
    if (_closed) return;
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
    _disposeAck = null;
    _teardown();
  }

  /// 回收 isolate 与接收端口。
  ///
  /// worker 已经退出时再 kill 是幂等的，不必区分「正常关闭」与「异常退出」。
  void _teardown() {
    try {
      _inbox.close();
    } catch (_) {
      // 忽略。
    }
    try {
      _isolate.kill(priority: Isolate.immediate);
    } catch (_) {
      // 忽略。
    }
    // 通知上层重建实例，别让运行时停在「假死」态。
    _onClosedOnce();
  }

  /// 调用 worker 内的一个方法，超时即终止整个运行时（插件死循环无法从外部
  /// 打断，只能杀 Isolate 重建）。
  Future<dynamic> call(
    String method,
    List<dynamic> args, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_closed) throw StateError('插件运行时已关闭');
    final id = _nextId++;
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    _commands.send({'id': id, 'method': method, 'args': args});
    try {
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      _pending.remove(id);
      await close();
      throw StateError('插件执行超时，已终止该插件运行时');
    }
  }

  /// 关闭运行时：先优雅释放 native 内存，限时等不到再强行结束 Isolate。
  ///
  /// QuickJS 的 JSRuntime/JSContext 是 FFI malloc 出来的 native 内存；
  /// `isolate.kill` 只终止 Dart isolate、不会回收它。必须先让 worker 执行
  /// `dispose`（走 `_js.dispose()` → `jsFreeRuntime`），否则每次闲置回收、
  /// 安装探测、加载失败都会泄漏一个引擎实例（上限 64MB）。
  ///
  /// [grace] 是等待 worker 回执的上限；超时（worker 卡死/已死）则直接 kill。
  Future<void> close({Duration grace = const Duration(seconds: 2)}) async {
    if (_closed) return;
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('插件运行时已关闭'));
      }
    }
    _pending.clear();

    // 尝试让 worker 释放 native 内存（死循环的 isolate 收不到消息也无妨，限时）。
    final ack = Completer<void>();
    _disposeAck = ack;
    try {
      _commands.send({
        'id': _disposeAckId,
        'method': 'dispose',
        'args': <dynamic>[],
      });
    } catch (_) {
      // 端口已断：跳过等待。
    }
    try {
      await ack.future.timeout(grace);
    } catch (_) {
      // 超时或异常：继续强杀。
    }
    _disposeAck = null;
    _teardown();
  }

  /// 保证 onClosed 只回调一次（正常关闭与异常退出两条路径可能都触发）。
  void _onClosedOnce() {
    final cb = onClosed;
    if (cb == null) return;
    onClosed = null;
    try {
      cb();
    } catch (_) {
      // 回调异常不影响关闭流程。
    }
  }
}

/// worker Isolate 入口。
Future<void> pluginWorkerMain(Map<String, dynamic> message) async {
  final reply = message['reply'] as SendPort;
  final commands = ReceivePort();
  // 先回传命令端口，主 isolate 收到后才算握手完成。
  reply.send(commands.sendPort);

  final engine = _WorkerEngine(
    reply: reply,
    fetchPolyfill: '${message['fetchPolyfill'] ?? ''}',
    stackSize: message['stackSize'] as int? ?? -1,
    memoryLimit: message['memoryLimit'] as int?,
    appVersion: '${message['appVersion'] ?? ''}',
    os: '${message['os'] ?? 'android'}',
    storageDir: '${message['storageDir'] ?? ''}',
    storageOwnerId: '${message['storageOwnerId'] ?? ''}',
  );

  await for (final dynamic raw in commands) {
    if (raw is! Map) continue;
    final id = raw['id'];
    if (id is! int) continue;
    final method = '${raw['method']}';
    final args = (raw['args'] as List?) ?? const [];
    try {
      final data = await engine.handle(method, args);
      reply.send({'id': id, 'ok': true, 'data': data});
    } on PluginCallException catch (e) {
      reply.send({
        'id': id,
        'ok': false,
        'error': e.message,
        'code': e.code,
        'retryable': e.retryable,
      });
    } catch (e) {
      reply.send({'id': id, 'ok': false, 'error': '$e'});
    }
  }
}

/// 运行在 worker Isolate 内的引擎与插件逻辑。
class _WorkerEngine {
  _WorkerEngine({
    required this.reply,
    required String fetchPolyfill,
    required int stackSize,
    int? memoryLimit,
    this.appVersion = '',
    this.os = 'android',
    this.storageDir = '',
    this.storageOwnerId = '',
  }) : _js = QuickJsRuntime2(stackSize: stackSize, memoryLimit: memoryLimit) {
    _js.onMessage('pluginLog', (dynamic args) => _log('plugin', args));
    _js.onMessage('lxLog', (dynamic args) => _log('lx', args));
    _js.onMessage('pmStorage', _handleStorage);
    _js.enableXhr();
    if (fetchPolyfill.isNotEmpty) {
      _js.evaluate(fetchPolyfill);
    }
    _js.enableHandlePromises();
    LxCompat.installBridges(_js);
    MusicfreeCompat.installBridges(_js);
    // LX 的 HTTP 请求已统一走 XHR（见 quickjs_engine 的 xhr 扩展），仅保留 zlib 桥。
    _js.onMessage('LxZlib', (dynamic args) => _lxZlib(args));
  }

  final SendPort reply;
  final QuickJsRuntime2 _js;

  /// 调用代数计数器：防止超时仍在跑的旧调用「迟到完成」污染新调用结果。
  int _invokeGen = 0;

  /// 宿主版本与平台标识，供插件 `env.appVersion` / `process.platform` 读取。
  final String appVersion;
  final String os;

  /// 插件持久化存储目录（主 Isolate 计算后传入，worker 内无路径服务）。
  final String storageDir;

  /// 宿主分配的稳定插件 id（`PluginRecord.id`，如 `pm.<hash>`）。
  ///
  /// 存储文件名、缓存前缀都用它，而不是插件自己声明的 id 或显示名：
  /// 规范已不再允许插件声明 id，卸载清理也按这个 id 找文件。
  final String storageOwnerId;

  /// PM 插件加载成功后才创建；LX/MusicFree 插件保持 null。
  PluginStorage? _storage;

  final Map<String, dynamic> sources = {};
  Map<String, List<String>> qualitys = const {};
  Map<String, dynamic>? updateAlert;
  bool initialized = false;
  String? initError;
  bool _loaded = false;

  /// 当前插件格式：`pm` / `musicfree` / `lx`。
  String _format = '';

  String _platform = '';
  String _version = '';
  String _author = '';
  String _description = '';

  void _log(String tag, dynamic args, {String level = 'info'}) {
    if (kDebugMode) debugPrint('[$tag] $args');
    reply.send({'type': 'log', 'tag': tag, 'message': '$args', 'level': level});
  }

  /// `ctx.storage` 的同步桥：入参可能已被引擎解析为 Map，返回 `{ok, value}` 信封。
  String _handleStorage(dynamic args) {
    dynamic payload;
    if (args is Map) {
      payload = args;
    } else if (args is List && args.isNotEmpty && args.first is Map) {
      payload = args.first;
    } else {
      try {
        payload = jsonDecode('$args');
      } catch (_) {
        return _storageError('存储桥参数不是合法 JSON');
      }
    }
    if (payload is! Map) return _storageError('存储桥参数必须是对象');
    try {
      final storage = _storage;
      if (storage == null) {
        throw const PluginStorageException('当前插件未启用持久化存储');
      }
      final op = '${payload['op']}';
      switch (op) {
        case 'get':
          final key = _storageKey(payload);
          if (!storage.has(key)) return '{"ok":true}';
          return jsonEncode({'ok': true, 'value': storage.get(key)});
        case 'set':
          final key = _storageKey(payload);
          if (!payload.containsKey('value')) {
            throw const PluginStorageException('value 必须是 JSON 可序列化值');
          }
          storage.set(key, payload['value']);
          return '{"ok":true}';
        case 'remove':
          return jsonEncode({
            'ok': true,
            'value': storage.remove(_storageKey(payload)),
          });
        case 'keys':
          return jsonEncode({'ok': true, 'value': storage.keys()});
        case 'clear':
          storage.clear();
          return '{"ok":true}';
        default:
          throw PluginStorageException('未知存储操作：$op');
      }
    } on PluginStorageException catch (e) {
      return _storageError(e.message);
    } catch (e) {
      return _storageError('存储操作失败：$e');
    }
  }

  String _storageKey(Map payload) {
    final key = payload['key'];
    if (key is! String) {
      throw const PluginStorageException('key 必须是字符串');
    }
    return key;
  }

  String _storageError(String message) =>
      jsonEncode({'ok': false, 'code': 'STORAGE_ERROR', 'message': message});

  /// 执行一段「注入代码」并在出错时抛出（这些段出错通常说明兼容层/加载流程
  /// 本身就坏了，静默继续只会让插件行为不可预期）。
  void _evalChecked(String code, {required String what}) {
    final r = _js.evaluate(code);
    if (r.isError) {
      throw StateError('注入代码执行失败($what): ${r.stringResult}');
    }
  }

  Future<dynamic> handle(String method, List<dynamic> args) async {
    switch (method) {
      case 'load':
        return _load(
          '${args[0]}',
          name: args.length > 1 ? '${args[1]}' : 'plugin',
          initTimeout: Duration(
            milliseconds: args.length > 2 ? (args[2] as int) : 20000,
          ),
          userVariables: args.length > 3 && args[3] is Map
              ? Map<String, dynamic>.from(args[3] as Map)
              : const {},
          auth: args.length > 4 && args[4] is Map
              ? Map<String, dynamic>.from(args[4] as Map)
              : null,
        );
      case 'invoke':
        return _invoke(
          '${args[0]}',
          (args[1] as List?) ?? const [],
          Duration(milliseconds: args.length > 2 ? (args[2] as int) : 20000),
        );
      case 'setAuth':
        // 宿主刷新凭证后回灌到 JS 状态，后续调用即读到新 token。
        final auth = args.isNotEmpty && args[0] is Map
            ? Map<String, dynamic>.from(args[0] as Map)
            : null;
        _js.evaluate('globalThis.__pmSetAuth(${jsonEncode(jsonEncode(auth))})');
        return true;
      case 'lxRequest':
        return _lxRequest(
          '${args[0]}',
          '${args[1]}',
          Map<String, dynamic>.from((args[2] as Map?) ?? const {}),
          Duration(milliseconds: args.length > 3 ? (args[3] as int) : 15000),
        );
      case 'ping':
        return true;
      case 'dispose':
        _js.dispose();
        return true;
      default:
        throw UnsupportedError('未知的插件运行时方法: $method');
    }
  }

  /// 加载插件源码并自动判定格式，返回可跨 Isolate 传输的元信息。
  Future<Map<String, dynamic>> _load(
    String source, {
    required String name,
    required Duration initTimeout,
    required Map<String, dynamic> userVariables,
    Map<String, dynamic>? auth,
  }) async {
    final meta = LxScriptMeta.parse(source);
    final scriptName = (meta.name?.trim().isNotEmpty ?? false)
        ? meta.name!.trim()
        : name;
    _platform = scriptName;
    _version = meta.version ?? '';
    _author = meta.author ?? '';
    _description = meta.description ?? '';
    sources.clear();
    qualitys = const {};
    updateAlert = null;
    initialized = false;
    initError = null;
    _format = '';
    _storage = null;

    _evalChecked(
      LxCompat.prelude(
        id: name,
        name: scriptName,
        version: meta.version ?? '',
        author: meta.author ?? '',
        description: meta.description ?? '',
        homepage: meta.homepage ?? '',
        // 部分脚本（如野花）会校验源码原文，必须传原始脚本。
        rawScript: source,
        userVariables: userVariables,
        appVersion: appVersion,
        os: os,
      ),
      what: 'lx.prelude',
    );
    // MusicFree 原始插件依赖 require("axios"/"he")，由兼容层在运行时注册。
    _evalChecked(MusicfreeCompat.bootstrap, what: 'musicfree.bootstrap');
    _evalChecked(LxCompat.bridge, what: 'lx.bridge');
    // PM 的全局命名空间：必须在插件源码执行前注入。
    _evalChecked(
      PmCompat.prelude(
        pluginId: name,
        settings: userVariables,
        auth: auth,
        hostVersion: appVersion,
        platform: os,
      ),
      what: 'pm.prelude',
    );

    // 不用 "use strict"：部分 LX 脚本依赖非严格模式的隐式全局赋值。
    //
    // 形参与 MusicFree 官方沙箱保持一致（含 URL / process）：插件常用
    // `process.platform` 判断运行环境，缺了会直接 ReferenceError。
    // URL 本运行时没有实现（QuickJS 不带），传 undefined —— 插件若 `new URL()`
    // 会得到明确的 TypeError，而不是被一个不完整的垫片误导。
    final wrapped =
        '''
(function(pm, require, __musicfree_require, module, exports, console, env, URL, process) {
try {
$source
} catch (e) {
  globalThis.__lx_loadError = String((e && e.message) || e);
}
})(globalThis.pm, __pluginRequire, __pluginRequire, __pluginModule, __pluginModule.exports, __pluginConsole, __pluginEnv, undefined, __pluginProcess);
''';
    final result = _js.evaluate(wrapped, sourceUrl: '$name.js');
    if (result.isError) {
      throw StateError('插件加载失败: ${result.stringResult}');
    }
    // parcel 打包插件只导出 default，铺平后才能被宿主按顶层方法读取。
    _evalChecked(
      MusicfreeCompat.normalizeExports,
      what: 'musicfree.normalizeExports',
    );
    _loaded = true;

    // ---- PM -----------------------------------------------------------
    final pmRaw = _evalRaw(PmCompat.reflect);
    if (pmRaw is Map) {
      final count = pmRaw['count'] is int ? pmRaw['count'] as int : 0;
      if (count != 1) {
        throw StateError('pm.definePlugin 必须顶层同步调用恰好一次（实际 $count 次）');
      }
      final loadError = _js
          .evaluate('globalThis.__lx_loadError || ""')
          .stringResult;
      if (loadError.isNotEmpty) {
        throw StateError('插件加载失败: $loadError');
      }
      final config = pmRaw['config'];
      if (config is! Map) {
        throw StateError('pm.definePlugin 的参数必须是对象');
      }
      final c = config.cast<String, dynamic>();
      _format = 'pm';
      // 插件自报的 id 只作为旧数据迁移线索；规范已不允许声明它。
      final declaredId = _pickString(c['id']) ?? '';
      // 宿主分配的稳定 id 才是身份标识（存储、缓存、卸载清理都用它）。
      // 没有传入时退回显示名，保证单测与旧调用路径仍能工作。
      final stableId = storageOwnerId.isNotEmpty ? storageOwnerId : name;
      if (declaredId.isNotEmpty && declaredId != stableId) {
        _log(
          'plugin',
          '插件声明了 id=$declaredId，宿主改用稳定 id=$stableId',
          level: 'warn',
        );
      }
      _js.evaluate(
        'globalThis.__pm_state.pluginId = ${jsonEncode(stableId)}',
      );
      if (storageDir.isNotEmpty) {
        final root = Directory(storageDir);
        // 旧版本按插件自报 id 存过文件：目标不存在时改名接续。
        PluginStorage.migrateFile(root, from: declaredId, to: stableId);
        _storage = PluginStorage(
          root,
          stableId,
          onWarn: (message) => _log('storage', message, level: 'warn'),
        );
      }
      final sources =
          (c['sources'] as List?)
              ?.whereType<Map>()
              .map((e) => e.cast<String, dynamic>())
              .toList() ??
          const <Map<String, dynamic>>[];
      final sourceKeys = [
        for (final s in sources)
          if (s['key'] is String && '${s['key']}'.trim().isNotEmpty)
            '${s['key']}'.trim(),
      ];
      final qualities = <String, List<String>>{
        for (final s in sources)
          '${s['key']}':
              (s['qualities'] as List?)?.map((e) => '$e').toList() ??
              const <String>[],
      };
      final searchTypes =
          (c['searchTypes'] as List?)?.map((e) => '$e').toList() ??
          const <String>[];
      return {
        'isLxCompat': false,
        'isPm': true,
        'format': 'pm',
        'id': declaredId,
        'name':
            _pickString(c['name']) ??
            (declaredId.isNotEmpty ? declaredId : stableId),
        'version': _pickString(c['version']) ?? '',
        'apiVersion': c['apiVersion'],
        'minHostVersion': c['minHostVersion'],
        'author': _pickString(c['author']) ?? '',
        'description': _pickString(c['description']) ?? '',
        'homepage': c['homepage'],
        'icon': c['icon'],
        'update': c['update'],
        'permissions':
            (c['permissions'] as List?)?.map((e) => '$e').toList() ??
            const <String>[],
        'capabilities':
            (c['capabilities'] as List?)?.map((e) => '$e').toList() ??
            const <String>[],
        'supportedMethods':
            (pmRaw['implementedMethods'] as List?)?.map((e) => '$e').toList() ??
            const <String>[],
        'searchTypes': searchTypes,
        'defaultSearchType': _pickString(c['defaultSearchType']) ?? '',
        'sources': sources,
        'settingsSchema':
            (c['settings'] as List?)
                ?.whereType<Map>()
                .map((e) => e.cast<String, dynamic>())
                .toList() ??
            const <Map<String, dynamic>>[],
        'loginMethods':
            (c['login'] is Map && (c['login'] as Map)['methods'] is List)
            ? ((c['login'] as Map)['methods'] as List)
                  .whereType<Map>()
                  .map((e) => e.cast<String, dynamic>())
                  .toList()
            : const <Map<String, dynamic>>[],
        'sourceKeys': sourceKeys,
        'qualitys': qualities,
        'srcUrl': (c['update'] is Map)
            ? _pickString((c['update'] as Map)['url'])
            : null,
        'updateAlert': null,
        'supportedSearchTypes': searchTypes,
        'cacheControl': '',
        'hints': const <String, List<String>>{},
        'userVariables': const <Map<String, dynamic>>[],
        'initialized': true,
        'initError': null,
        'warning': pmRaw['moduleExportsTouched'] == true
            ? 'PM 插件同时写入了 module.exports，已按 PM 处理'
            : null,
      };
    }

    final reflect =
        _evalRaw('''
(function() {
  var m = __pluginModule.exports;
  if (!m || typeof m !== 'object') return { methods: [] };
  var methods = Object.keys(m).filter(function(k) {
    return typeof m[k] === 'function';
  });
  var declaredKeys = Array.isArray(m.sourceKeys) ? m.sourceKeys
    : (typeof m.lxSource === 'string' && m.lxSource ? [m.lxSource] : []);
  return {
    methods: methods,
    sourceKeys: declaredKeys,
    platform: m.platform || '',
    version: m.version || '',
    author: m.author || '',
    description: m.description || '',
    srcUrl: m.srcUrl || '',
    supportedSearchTypes: Array.isArray(m.supportedSearchType) ? m.supportedSearchType : [],
    defaultSearchType: typeof m.defaultSearchType === 'string' ? m.defaultSearchType : '',
    cacheControl: typeof m.cacheControl === 'string' ? m.cacheControl : '',
    // 插件声明的操作提示：{ 方法名: [提示文本] }，导入歌单/单曲前展示。
    hints: (function () {
      var out = {};
      var src = m.hints;
      if (!src || typeof src !== 'object') return out;
      Object.keys(src).forEach(function (method) {
        var list = src[method];
        if (Array.isArray(list)) {
          out[method] = list
            .filter(function (it) { return typeof it === 'string' && it; });
        } else if (typeof list === 'string' && list) {
          out[method] = [list];
        }
      });
      return out;
    })(),
    // 插件声明的用户变量：[{key, name, hint}]，宿主据此渲染配置表单。
    userVariables: Array.isArray(m.userVariables)
      ? m.userVariables
          .filter(function (it) { return it && typeof it.key === 'string' && it.key; })
          .map(function (it) {
            return {
              key: it.key,
              name: typeof it.name === 'string' ? it.name : '',
              hint: typeof it.hint === 'string' ? it.hint : ''
            };
          })
      : []
  };
})()
''') as Map<String, dynamic>? ??
        const {};

    final methods = (reflect['methods'] as List?)?.cast<String>() ?? const [];

    if (methods.isNotEmpty) {
      // 顶层代码抛异常时模块可能已导出部分方法，静默成功会掩盖问题。
      final loadError = _evalRaw('globalThis.__lx_loadError || null');
      if (loadError is String && loadError.isNotEmpty) {
        // worker isolate 里的 AppLogger 未初始化（_dir/_file 为空，写不进文件）；
        // 经 log 端口回主 isolate 落盘。
        _log(
          'lx',
          '插件加载时有异常[$scriptName]: ${elide(loadError, max: 200)}',
          level: 'error',
        );
      }
      final platform = _pickString(reflect['platform']) ?? _platform;
      _platform = platform;
      _version = _pickString(reflect['version']) ?? _version;
      _author = _pickString(reflect['author']) ?? _author;
      _description = _pickString(reflect['description']) ?? _description;
      final declaredKeys =
          (reflect['sourceKeys'] as List?)?.map((e) => '$e').toList() ??
          const [];
      _format = 'musicfree';
      return {
        'isLxCompat': false,
        'isPm': false,
        'format': 'musicfree',
        'platform': platform,
        'version': _version,
        'author': _author,
        'description': _description,
        'supportedMethods': methods,
        'srcUrl': _pickString(reflect['srcUrl']),
        'sourceKeys': declaredKeys.isEmpty ? [platform] : declaredKeys,
        'qualitys': const <String, List<String>>{},
        'updateAlert': null,
        'supportedSearchTypes':
            (reflect['supportedSearchTypes'] as List?)
                ?.map((e) => '$e')
                .toList() ??
            const <String>[],
        'defaultSearchType': _pickString(reflect['defaultSearchType']) ?? '',
        'cacheControl': _pickString(reflect['cacheControl']) ?? '',
        'hints':
            (reflect['hints'] as Map?)?.map(
              (k, v) => MapEntry(
                '$k',
                (v as List?)?.map((e) => '$e').toList() ?? const <String>[],
              ),
            ) ??
            const <String, List<String>>{},
        'userVariables':
            (reflect['userVariables'] as List?)
                ?.whereType<Map>()
                .map((e) => e.cast<String, dynamic>())
                .toList() ??
            const <Map<String, dynamic>>[],
        'initialized': initialized,
        'initError': initError,
      };
    }

    // 没有导出方法：只有注册过 LX handler / 上报过 inited 才算 LX 脚本。
    final looksLx =
        _evalRaw(
          'typeof __lx_requestHandler === "function" || '
          'globalThis.__lx_initPayload !== undefined',
        ) ==
        true;
    if (!looksLx) {
      final loadError = _evalRaw('globalThis.__lx_loadError || null');
      if (loadError is String && loadError.isNotEmpty) {
        throw StateError('插件加载失败: $loadError');
      }
      throw StateError('无法识别的插件格式：既没有导出插件方法，也不是 LX 音源脚本');
    }

    final ok = await _waitForInit(initTimeout);
    if (!ok) {
      throw StateError('LX 脚本初始化失败: ${initError ?? "未知原因"}');
    }

    // LX 脚本只暴露取链。歌词等能力交给其它格式的插件：LX 生态各源
    // 返回结构不统一，宿主无法稳定归一（见 lx_compat 的 exports 注释）。
    final lxMethods = <String>['getMediaSource'];

    return {
      'isLxCompat': true,
      'isPm': false,
      'format': 'lx',
      'platform': _platform,
      'version': _version,
      'author': _author,
      'description': _description,
      'supportedMethods': lxMethods,
      'srcUrl': _pickString(updateAlert?['updateUrl']),
      // 宿主需要 sources 判断音源与各音源的音质档位。
      'sources': sources,
      'sourceKeys': sources.keys.toList()..sort(),
      'qualitys': qualitys,
      'updateAlert': updateAlert,
      // LX 脚本没有 cacheControl / userVariables 声明，给空值保持结构一致。
      'cacheControl': '',
      'userVariables': const <Map<String, dynamic>>[],
      'initialized': initialized,
      'initError': initError,
    };
  }

  String? _pickString(dynamic value) {
    if (value is String && value.trim().isNotEmpty) return value.trim();
    return null;
  }

  Future<bool> _waitForInit(Duration timeout) async {
    if (initialized) return true;
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      final state =
          _evalRaw('''(function() {
  return {
    init: globalThis.__lx_initPayload !== undefined,
    err: globalThis.__lx_loadError || null
  };
})()''') as Map<String, dynamic>? ??
          const {};
      final err = state['err'];
      if (err is String && err.isNotEmpty) {
        initError = err;
        return false;
      }
      if (state['init'] == true) {
        // 给脚本一个微任务窗口把 send('inited') 后的收尾逻辑跑完。
        await Future<void>.delayed(const Duration(milliseconds: 5));
        _js.executePendingJob();
        return _finalizeLx();
      }
      // 轮询间隔放宽到 20ms：`executePendingJob` 才是推进初始化的关键，
      // 但 10ms 一下意义不大且空转更频繁；20ms 在响应速度与 CPU 占用间平衡。
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    initError = '初始化超时';
    return false;
  }

  bool _finalizeLx() {
    final payload = _evalRaw(
      'globalThis.__lx_initPayload || null',
    ) as Map<String, dynamic>?;
    if (payload != null && payload['status'] == false) {
      initError = '${payload['message'] ?? '初始化失败'}';
      return false;
    }
    final declared = payload?['sources'];
    if (declared is Map) {
      sources
        ..clear()
        ..addAll(declared.cast<String, dynamic>());
    }
    qualitys = {
      for (final entry in sources.entries) entry.key: _qualitysOf(entry.value),
    };
    updateAlert = _evalRaw(
      'globalThis.__lx_updateAlert || null',
    ) as Map<String, dynamic>?;
    _evalChecked(
      LxCompat.createVirtualExports(
        platform: _platform,
        version: _version,
        author: _author,
        description: _description,
      ),
      what: 'lx.createVirtualExports',
    );
    initialized = true;
    return true;
  }

  List<String> _qualitysOf(dynamic value) {
    if (value is List) return value.map((e) => '$e').toList();
    if (value is Map) {
      final q = value['qualitys'];
      if (q is List) return q.map((e) => '$e').toList();
    }
    return const [];
  }

  Future<dynamic> _invoke(
    String method,
    List<dynamic> args,
    Duration timeout,
  ) async {
    if (!_loaded) throw StateError('插件尚未加载');
    if (_format == 'pm') return _invokePm(method, args, timeout);
    final argsJson = jsonEncode(args);
    // 调用代数：每次调用 +1，IIFE 捕获本次代数，完成时代数不符则丢弃写入。
    // 防止上一次超时仍在跑的 async 调用「迟到完成」污染本次结果。
    final gen = ++_invokeGen;
    _js.evaluate('''
      // 代数必须先于 IIFE 写入：IIFE 里「同步抛错」和「方法未实现」两条分支
      // 会在 await 之前就执行到代数判断。若此时 __invokeGen 还是旧值，
      // 结果永远写不进去，轮询只能空转到超时，插件真实的错误信息随之丢失
      // （表现为「请先登录」变成「调用超时」）。
      globalThis.__invokeGen = $gen;
      globalThis.__lastResult = undefined;
      globalThis.__lastError = undefined;
      (async function() {
        try {
          var fn = __pluginModule.exports && __pluginModule.exports['$method'];
          if (typeof fn !== 'function') {
            if (globalThis.__invokeGen === $gen) __lastResult = { __unsupported: true };
            return;
          }
          var a = JSON.parse(${jsonEncode(argsJson)});
          var r = await fn.apply(__pluginModule.exports, a);
          if (globalThis.__invokeGen !== $gen) return;
          __lastResult = (r === undefined ? null : r);
        } catch (e) {
          if (globalThis.__invokeGen !== $gen) return;
          // 与 PM 路径同构：错误码必须一起回传。
          //
          // 原先只记 message，于是 MusicFree 插件抛的 `AUTH_EXPIRED`
          // 到宿主侧就成了普通字符串，AUTH 自动续期这条链路对它们
          // 完全失效（永远识别不出该续期）。
          var hasCode = !!(e && e.code);
          __lastError = {
            message: (e && e.message) ? e.message : String(e),
            code: hasCode ? String(e.code) : 'UPSTREAM_ERROR',
            retryable: hasCode ? !!(e && e.retryable) : true
          };
        }
      })();
    ''');

    // 轮询只查轻量标志位：结果可能上百条，每轮序列化大 JSON 会拖慢执行。
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      final done = _js.evaluate(
        '(globalThis.__invokeGen === $gen && '
        '(globalThis.__lastResult !== undefined || '
        'globalThis.__lastError !== undefined)) ? "1" : "0"',
      );
      if (done.stringResult.contains('1')) {
        final state = _js.evaluate(
          'JSON.stringify({r: globalThis.__lastResult, e: globalThis.__lastError})',
        );
        final map = jsonDecode(state.stringResult) as Map<String, dynamic>;
        final error = map['e'];
        if (error is Map) {
          throw PluginCallException(
            '${error['message'] ?? '插件方法异常'}',
            code: error['code'] is String ? error['code'] as String : null,
            retryable: error['retryable'] == true,
          );
        }
        if (error != null) throw StateError('插件方法异常: $error');
        final value = map['r'];
        if (value is Map && value['__unsupported'] == true) {
          throw UnsupportedError('插件未实现 $method');
        }
        return value;
      }
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    throw StateError('调用 $method 超时');
  }

  /// PM 调用：`fn(ctx, params)`，错误码随异常一起回传。
  Future<dynamic> _invokePm(
    String method,
    List<dynamic> args,
    Duration timeout,
  ) async {
    final params = args.isNotEmpty ? args[0] : const <String, dynamic>{};
    final sourceKey = args.length > 1 && args[1] is String
        ? args[1] as String
        : null;
    final paramsLiteral = jsonEncode(jsonEncode(params));
    final gen = ++_invokeGen;
    _js.evaluate('''
      globalThis.__pm_result = undefined;
      globalThis.__pm_error = undefined;
      globalThis.__pm_unsupported = false;
      globalThis.__pmGen = $gen;
      (async function () {
        try {
          var s = globalThis.__pm_state;
          var c = s && s.defs && s.defs.length === 1 ? s.defs[0] : null;
          var fn = c ? c['$method'] : null;
          if (typeof fn !== 'function') {
            if (globalThis.__pmGen === $gen) globalThis.__pm_unsupported = true;
            return;
          }
          var params = JSON.parse($paramsLiteral);
          var ctx = globalThis.__pm_makeCtx(${jsonEncode(sourceKey)});
          var r = await fn(ctx, params);
          if (globalThis.__pmGen !== $gen) return;
          globalThis.__pm_result = (r === undefined ? null : r);
        } catch (e) {
          if (globalThis.__pmGen !== $gen) return;
          var hasCode = !!(e && e.code);
          globalThis.__pm_error = {
            message: (e && e.message) ? e.message : String(e),
            code: hasCode ? String(e.code) : 'UPSTREAM_ERROR',
            retryable: hasCode ? !!(e && e.retryable) : true
          };
        }
      })();
    ''');

    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      final done = _js.evaluate(
        '(globalThis.__pmGen === $gen && '
        '(globalThis.__pm_result !== undefined || '
        'globalThis.__pm_error !== undefined || '
        'globalThis.__pm_unsupported === true)) ? "1" : "0"',
      );
      if (done.stringResult.contains('1')) {
        if (_js.evaluate('globalThis.__pm_unsupported === true').stringResult ==
            'true') {
          throw PluginCallException('插件未实现 $method', code: 'UNSUPPORTED');
        }
        final state = _js.evaluate(
          'JSON.stringify({r: globalThis.__pm_result, e: globalThis.__pm_error})',
        );
        final map = jsonDecode(state.stringResult) as Map<String, dynamic>;
        final error = map['e'];
        if (error is Map) {
          final message = '${error['message'] ?? '插件方法异常'}';
          final code = error['code'] is String ? error['code'] as String : null;
          throw PluginCallException(
            message,
            code: code,
            retryable: error['retryable'] == true,
          );
        }
        return map['r'];
      }
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    throw PluginCallException(
      '调用 $method 超时',
      code: 'UPSTREAM_ERROR',
      retryable: true,
    );
  }

  Future<dynamic> _lxRequest(
    String source,
    String action,
    Map<String, dynamic> info,
    Duration timeout,
  ) async {
    if (!initialized) throw StateError('该插件不是 LX 音源脚本，未初始化');

    final gen = ++_invokeGen;
    _js.evaluate('''
      globalThis.__lx_result = undefined;
      globalThis.__lx_resultError = undefined;
      globalThis.__lx_requestInFlight = true;
      globalThis.__lxGen = $gen;
      (function() {
        var handler = __lx_requestHandler;
        if (typeof handler !== 'function') {
          if (globalThis.__lxGen === $gen) {
            __lx_resultError = 'request handler is not defined';
            __lx_requestInFlight = false;
          }
          return;
        }
        Promise.resolve()
          .then(function() {
            return handler({ source: ${jsonEncode(source)}, action: ${jsonEncode(action)}, info: ${jsonEncode(info)} });
          })
          .then(function(r) {
            if (globalThis.__lxGen !== $gen) return;
            __lx_result = r; __lx_requestInFlight = false;
          })
          .catch(function(e) {
            if (globalThis.__lxGen !== $gen) return;
            __lx_resultError = (e && e.message) || String(e); __lx_requestInFlight = false;
          });
      })();
    ''');

    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      // 先查轻量标志位（代数一致才算本次的 done），done 后再一次性取结果，
      // 避免每 5ms 就把可能很大的歌词对象 JSON.stringify 一遍。
      final done = _js.evaluate(
        '(globalThis.__lxGen === $gen && globalThis.__lx_requestInFlight === false)'
        ' ? "1" : "0"',
      );
      if (done.stringResult.contains('1')) {
        final state = _js.evaluate(
          'JSON.stringify({ done: true, '
          'r: globalThis.__lx_result === undefined ? null : globalThis.__lx_result, '
          'e: globalThis.__lx_resultError || null })',
        );
        final map = jsonDecode(state.stringResult) as Map<String, dynamic>;
        if (map['e'] != null) throw StateError('LX 请求失败: ${map['e']}');
        return map['r'];
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw StateError('LX 请求超时');
  }

  // ---- LX zlib 桥 ------------------------------------------------------

  /// JS 侧 `sendMessage(channel, JSON.stringify(x))` 会被引擎解析成 Map/List，
  /// 但旧路径也可能直接传字符串，这里统一兼容。
  Map<String, dynamic> _mapArg(dynamic raw) {
    if (raw is Map) return raw.cast<String, dynamic>();
    if (raw is String) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } catch (_) {
        // 非法 JSON。
      }
    }
    return const {};
  }

  dynamic _lxZlib(dynamic raw) {
    try {
      final msg = _mapArg(raw);
      final op = '${msg['op']}';
      final data = base64Decode('${msg['data']}');
      List<int> out;
      if (op == 'inflate') {
        final isGzip = data.length >= 2 && data[0] == 0x1f && data[1] == 0x8b;
        out = isGzip ? gzip.decode(data) : zlib.decode(data);
      } else if (op == 'deflate') {
        out = zlib.encode(data);
      } else {
        return jsonEncode({'error': 'unsupported zlib op: $op'});
      }
      return jsonEncode({'data': base64Encode(out)});
    } catch (e) {
      return jsonEncode({'error': '$e'});
    }
  }

  dynamic _evalRaw(String expr) {
    final result = _js.evaluate('JSON.stringify($expr)');
    if (result.isError) throw StateError('求值失败: ${result.stringResult}');
    final text = result.stringResult;
    if (text == 'undefined' || text == 'null') return null;
    try {
      // 只解一层。`JSON.stringify` 的产物本身就是目标值的序列化形式：
      // 值是字符串时得到 `"abc"`，解一次就是 `abc`。
      //
      // 不要「再解一次以防 evaluate 多包一层」：evaluate 返回的就是上面
      // 那句 JSON.stringify 的结果，不存在额外包装。多解一层会把内容恰好
      // 是合法 JSON 的字符串（如插件上报的错误信息 `{"code":1}`）变成
      // Map，调用方按 String 判断时会认不出来，错误信息就此丢失。
      return jsonDecode(text);
    } catch (_) {
      return text;
    }
  }
}
