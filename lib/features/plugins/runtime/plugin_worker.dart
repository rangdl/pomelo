import '../../../shared/logging/app_logger.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip, zlib;
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:quickjs_engine/extensions/xhr.dart';
import 'package:quickjs_engine/quickjs_engine.dart';

import 'lx_compat.dart';
import 'musicfree_compat.dart';
import 'pm_compat.dart';

/// 插件方法调用失败（带标准错误码），用于宿主按 code 决定是否兜底。
class PluginCallException implements Exception {
  PluginCallException(
    this.message, {
    this.code,
    this.retryable = false,
  });

  final String message;
  final String? code;
  final bool retryable;

  @override
  String toString() => message;
}

/// 插件 worker 进程内运行的 JS 引擎句柄（主 isolate 侧）。
///
/// 每个插件跑在独立 Isolate 里：插件脚本死循环/疯狂递归只会卡住该 Isolate，
/// UI isolate 依然流畅；超时后直接 kill 掉 Isolate 即可彻底止损。
class PluginHost {
  PluginHost._(this._isolate, this._commands, this._inbox);

  final Isolate _isolate;
  final SendPort _commands;
  final ReceivePort _inbox;

  final Map<int, Completer<dynamic>> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  /// 插件日志回调（`[plugin]` / `[lx]`）。
  void Function(String tag, String message)? onLog;

  /// 启动 worker 并完成握手。
  static Future<PluginHost> spawn({
    required String fetchPolyfill,
    int stackSize = 1024 * 1024,
    int? memoryLimit,
    String appVersion = '',
    String os = 'android',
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
        host?.onLog?.call('${map['tag']}', '${map['message']}');
        return;
      }
      final id = map['id'];
      if (id is! int) return;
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
  void _failAll(Object error) {
    if (_closed) return;
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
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

  /// 关闭运行时：先尝试优雅释放，再强行结束 Isolate。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('插件运行时已关闭'));
      }
    }
    _pending.clear();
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
    stackSize: message['stackSize'] as int? ?? 1024 * 1024,
    memoryLimit: message['memoryLimit'] as int?,
    appVersion: '${message['appVersion'] ?? ''}',
    os: '${message['os'] ?? 'android'}',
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
  }) : _js = QuickJsRuntime2(stackSize: stackSize, memoryLimit: memoryLimit) {
    _js.onMessage('pluginLog', (dynamic args) => _log('plugin', args));
    _js.onMessage('lxLog', (dynamic args) => _log('lx', args));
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

  /// 宿主版本与平台标识，供插件 `env.appVersion` / `process.platform` 读取。
  final String appVersion;
  final String os;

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

  void _log(String tag, dynamic args) {
    if (kDebugMode) debugPrint('[$tag] $args');
    reply.send({'type': 'log', 'tag': tag, 'message': '$args'});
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
        _js.evaluate(
          'globalThis.__pmSetAuth(${jsonEncode(jsonEncode(auth))})',
        );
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

    _js.evaluate(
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
    );
    // MusicFree 原始插件依赖 require("axios"/"he")，由兼容层在运行时注册。
    _js.evaluate(MusicfreeCompat.bootstrap);
    _js.evaluate(LxCompat.bridge);
    // PM v1 的全局命名空间：必须在插件源码执行前注入。
    _js.evaluate(
      PmCompat.prelude(
        pluginId: name,
        settings: userVariables,
        auth: auth,
        hostVersion: appVersion,
        platform: os,
      ),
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
    _js.evaluate(MusicfreeCompat.normalizeExports);
    _loaded = true;

    // ---- PM v1 -----------------------------------------------------------
    final pmRaw = _evalRaw(PmCompat.reflect);
    if (pmRaw is Map) {
      final count = pmRaw['count'] is int ? pmRaw['count'] as int : 0;
      if (count != 1) {
        throw StateError('pm.definePlugin 必须顶层同步调用恰好一次（实际 $count 次）');
      }
      final loadError =
          _js.evaluate('globalThis.__lx_loadError || ""').stringResult;
      if (loadError.isNotEmpty) {
        throw StateError('插件加载失败: $loadError');
      }
      final config = pmRaw['config'];
      if (config is! Map) {
        throw StateError('pm.definePlugin 的参数必须是对象');
      }
      final c = config.cast<String, dynamic>();
      _format = 'pm';
      final id = _pickString(c['id']) ?? '';
      if (id.isNotEmpty) {
        _js.evaluate('globalThis.__pm_state.pluginId = ${jsonEncode(id)}');
      }
      final sources = (c['sources'] as List?)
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
      final searchTypes = (c['searchTypes'] as List?)
              ?.map((e) => '$e')
              .toList() ??
          const <String>[];
      return {
        'isLxCompat': false,
        'isPm': true,
        'format': 'pm',
        'id': id,
        'name': _pickString(c['name']) ?? id,
        'version': _pickString(c['version']) ?? '',
        'apiVersion': c['apiVersion'],
        'minHostVersion': c['minHostVersion'],
        'author': _pickString(c['author']) ?? '',
        'description': _pickString(c['description']) ?? '',
        'homepage': c['homepage'],
        'icon': c['icon'],
        'update': c['update'],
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
        'loginMethods': (c['login'] is Map && (c['login'] as Map)['methods'] is List)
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
            ? 'PM v1 插件同时写入了 module.exports，已按 PM 处理'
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
        AppLogger.instance.error(
          LogModule.plugin,
          '插件加载时有异常',
          fields: {'script': scriptName, 'reason': elide(loadError, max: 200)},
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
        'hints': (reflect['hints'] as Map?)?.map(
              (k, v) => MapEntry(
                '$k',
                (v as List?)?.map((e) => '$e').toList() ?? const <String>[],
              ),
            ) ??
            const <String, List<String>>{},
        'userVariables': (reflect['userVariables'] as List?)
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

    final lxMethods = <String>['getMediaSource'];
    if (_lxSupportsAction('lyric')) lxMethods.add('getLyric');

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
      // 宿主需要 sources 判断音源能力（也用于歌词等 action 探测）。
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
      await Future<void>.delayed(const Duration(milliseconds: 10));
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
    _js.evaluate(
      LxCompat.createVirtualExports(
        platform: _platform,
        version: _version,
        author: _author,
        description: _description,
      ),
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

  bool _lxSupportsAction(String action) {
    for (final value in sources.values) {
      if (value is Map) {
        final actions = value['actions'];
        if (actions is List && actions.map((e) => '$e').contains(action)) {
          return true;
        }
      }
    }
    return false;
  }

  Future<dynamic> _invoke(
    String method,
    List<dynamic> args,
    Duration timeout,
  ) async {
    if (!_loaded) throw StateError('插件尚未加载');
    if (_format == 'pm') return _invokePm(method, args, timeout);
    final argsJson = jsonEncode(args);
    _js.evaluate('''
      globalThis.__lastResult = undefined;
      globalThis.__lastError = undefined;
      (async function() {
        try {
          var fn = __pluginModule.exports && __pluginModule.exports['$method'];
          if (typeof fn !== 'function') {
            __lastResult = { __unsupported: true };
            return;
          }
          var a = JSON.parse(${jsonEncode(argsJson)});
          var r = await fn.apply(__pluginModule.exports, a);
          __lastResult = (r === undefined ? null : r);
        } catch (e) {
          __lastError = (e && e.message) ? e.message : String(e);
        }
      })();
    ''');

    // 轮询只查轻量标志位：结果可能上百条，每轮序列化大 JSON 会拖慢执行。
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      final done = _js.evaluate(
        '(globalThis.__lastResult !== undefined || '
        'globalThis.__lastError !== undefined) ? "1" : "0"',
      );
      if (done.stringResult.contains('1')) {
        final state = _js.evaluate(
          'JSON.stringify({r: globalThis.__lastResult, e: globalThis.__lastError})',
        );
        final map = jsonDecode(state.stringResult) as Map<String, dynamic>;
        if (map['e'] != null) throw StateError('插件方法异常: ${map['e']}');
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

  /// PM v1 调用：`fn(ctx, params)`，错误码随异常一起回传。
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
    _js.evaluate('''
      globalThis.__pm_result = undefined;
      globalThis.__pm_error = undefined;
      globalThis.__pm_unsupported = false;
      (async function () {
        try {
          var s = globalThis.__pm_state;
          var c = s && s.defs && s.defs.length === 1 ? s.defs[0] : null;
          var fn = c ? c['$method'] : null;
          if (typeof fn !== 'function') {
            globalThis.__pm_unsupported = true;
            return;
          }
          var params = JSON.parse($paramsLiteral);
          var ctx = globalThis.__pm_makeCtx(${jsonEncode(sourceKey)});
          var r = await fn(ctx, params);
          globalThis.__pm_result = (r === undefined ? null : r);
        } catch (e) {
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
        '(globalThis.__pm_result !== undefined || '
        'globalThis.__pm_error !== undefined || '
        'globalThis.__pm_unsupported === true) ? "1" : "0"',
      );
      if (done.stringResult.contains('1')) {
        if (_js.evaluate('globalThis.__pm_unsupported === true').stringResult ==
            'true') {
          throw PluginCallException(
            '插件未实现 $method',
            code: 'UNSUPPORTED',
          );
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

    _js.evaluate('''
      globalThis.__lx_result = undefined;
      globalThis.__lx_resultError = undefined;
      globalThis.__lx_requestInFlight = true;
      (function() {
        var handler = __lx_requestHandler;
        if (typeof handler !== 'function') {
          __lx_resultError = 'request handler is not defined';
          __lx_requestInFlight = false;
          return;
        }
        Promise.resolve()
          .then(function() {
            return handler({ source: ${jsonEncode(source)}, action: ${jsonEncode(action)}, info: ${jsonEncode(info)} });
          })
          .then(function(r) { __lx_result = r; __lx_requestInFlight = false; })
          .catch(function(e) { __lx_resultError = (e && e.message) || String(e); __lx_requestInFlight = false; });
      })();
    ''');

    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      _js.executePendingJob();
      final state = _js.evaluate(
        'JSON.stringify({ done: globalThis.__lx_requestInFlight === false, '
        'r: globalThis.__lx_result === undefined ? null : globalThis.__lx_result, '
        'e: globalThis.__lx_resultError || null })',
      );
      final map = jsonDecode(state.stringResult) as Map<String, dynamic>;
      if (map['done'] == true) {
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
      final decoded = jsonDecode(text);
      // evaluate 可能把字符串结果再包一层引号，先解包一次。
      if (decoded is String) return jsonDecode(decoded);
      return decoded;
    } catch (_) {
      return text;
    }
  }
}
