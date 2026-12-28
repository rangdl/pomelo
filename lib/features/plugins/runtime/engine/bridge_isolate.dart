import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show NativePort;
import 'dart:io' show Directory, gzip, zlib;
import 'dart:isolate';
import 'dart:math';

import 'package:html/parser.dart' as html_parser;
import 'package:quickjs_engine/extensions/xhr.dart';
import 'package:quickjs_engine/quickjs_engine.dart';

import '../lx_crypto.dart';
import '../plugin_storage.dart';

/// 回调服务 isolate 的句柄：控制端口（注册引擎/更新存储配置）与 Native Port
/// （native 通过 Dart_PostCObject 投递 call 请求）。
class PluginBridgeHandle {
  PluginBridgeHandle({required this.control, required this.nativePort});

  final SendPort control;
  final int nativePort;
}

/// 启动单例回调服务 isolate。
///
/// 回调服务 isolate 只做非阻塞 FFI（`pomelo_complete_call`），
/// **绝不调用 `PomeloEngine.invoke`**，否则会与正在等待回复的引擎线程死锁。
Future<PluginBridgeHandle> startPluginBridge() async {
  final ready = ReceivePort();
  await Isolate.spawn(
    _bridgeMain,
    ready.sendPort,
    debugName: 'pomelo-plugin-bridge',
  );
  final msg = await ready.first.timeout(const Duration(seconds: 10));
  ready.close();
  if (msg is Map) {
    return PluginBridgeHandle(
      control: msg['control'] as SendPort,
      nativePort: msg['nativePort'] as int,
    );
  }
  throw StateError('回调服务 isolate 启动失败');
}

Future<PluginBridgeHandle>? _pluginBridgeFuture;

/// 进程内单例回调服务 isolate（首次调用时启动）。
Future<PluginBridgeHandle> ensurePluginBridge() async {
  final existing = _pluginBridgeFuture;
  if (existing != null) return existing;
  final future = startPluginBridge();
  _pluginBridgeFuture = future;
  try {
    return await future;
  } catch (_) {
    _pluginBridgeFuture = null;
    rethrow;
  }
}

Future<void> _bridgeMain(SendPort ready) async {
  final inbox = ReceivePort();
  final router = _BridgeRouter();
  ready.send({
    'control': inbox.sendPort,
    'nativePort': inbox.sendPort.nativePort,
  });
  inbox.listen((dynamic message) {
    if (message is String) {
      _handleNativeMessage(router, message);
      return;
    }
    if (message is Map) {
      _handleControl(router, message.cast<dynamic, dynamic>());
    }
  });
}

void _handleNativeMessage(_BridgeRouter router, String raw) {
  Map<String, dynamic> map;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    map = decoded.cast<String, dynamic>();
  } catch (_) {
    return;
  }
  if (map['kind'] != 'call') return;
  final engineId = map['engineId'];
  final callId = map['callId'];
  final request = map['request'];
  if (engineId is! int || callId is! int || request is! String) return;
  // 不 await：允许同一引擎的多个异步 XHR 并发处理。
  unawaited(router.handleCall(engineId, callId, request));
}

void _handleControl(_BridgeRouter router, Map<dynamic, dynamic> message) {
  final cmd = '${message['cmd'] ?? ''}';
  final reply = message['reply'];
  final engineId = message['engineId'];
  switch (cmd) {
    case 'register':
      if (engineId is int) {
        router.register(
          engineId,
          storageDir: '${message['storageDir'] ?? ''}',
          storageOwnerId: '${message['storageOwnerId'] ?? ''}',
        );
      }
      if (reply is SendPort) reply.send(true);
      break;
    case 'updateStorage':
      if (engineId is int) {
        router.updateStorageOwner(
          engineId,
          '${message['storageOwnerId'] ?? ''}',
        );
      }
      if (reply is SendPort) reply.send(true);
      break;
    case 'unregister':
      if (engineId is int) router.unregister(engineId);
      if (reply is SendPort) reply.send(true);
      break;
  }
}

class _BridgeException implements Exception {
  _BridgeException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => message;
}

class _EngineBridgeContext {
  _EngineBridgeContext({
    required this.storageDir,
    required this.storageOwnerId,
  });

  final String storageDir;
  String storageOwnerId;
  PluginStorage? _storage;
  final Set<int> abortedXhr = <int>{};

  PluginStorage? storage({required void Function(String) onWarn}) {
    if (storageDir.isEmpty || storageOwnerId.isEmpty) return null;
    return _storage ??= PluginStorage(
      Directory(storageDir),
      storageOwnerId,
      onWarn: onWarn,
    );
  }
}

class _BridgeRouter {
  final Map<int, _EngineBridgeContext> _contexts = {};

  void register(
    int engineId, {
    required String storageDir,
    required String storageOwnerId,
  }) {
    _contexts[engineId] = _EngineBridgeContext(
      storageDir: storageDir,
      storageOwnerId: storageOwnerId,
    );
  }

  void updateStorageOwner(int engineId, String ownerId) {
    final ctx = _contexts[engineId];
    if (ctx == null) return;
    if (ctx.storageOwnerId != ownerId) {
      ctx.storageOwnerId = ownerId;
      ctx._storage = null;
    }
  }

  void unregister(int engineId) {
    _contexts.remove(engineId);
  }

  Future<void> handleCall(int engineId, int callId, String request) async {
    String response;
    try {
      final decoded = jsonDecode(request);
      final req = decoded is Map ? decoded.cast<String, dynamic>() : const {};
      final target = '${req['target'] ?? ''}';
      final op = '${req['op'] ?? ''}';
      final args = req['args'];
      final data = await _dispatch(engineId, target, op, args);
      response = jsonEncode({'ok': true, 'data': data});
    } on _BridgeException catch (e) {
      response = jsonEncode({
        'ok': false,
        'error': {'code': e.code, 'message': e.message},
      });
    } catch (e) {
      response = jsonEncode({
        'ok': false,
        'error': {'code': 'BRIDGE_ERROR', 'message': '$e'},
      });
    }
    // 必须恰好回复一次（成功或失败都走这里）。
    PomeloEngine.completeCall(engineId, callId, response);
  }

  Future<dynamic> _dispatch(
    int engineId,
    String target,
    String op,
    dynamic args,
  ) async {
    switch (target) {
      case 'crypto':
        return _crypto(op, args);
      case 'zlib':
        return _zlib(op, args);
      case 'storage':
        return _storage(engineId, op, args);
      case 'xhr':
        return _xhr(engineId, op, args);
      default:
        throw _BridgeException('UNSUPPORTED', '未知桥接目标：$target');
    }
  }

  Map<String, dynamic> _asMap(dynamic args) {
    if (args is Map) return args.cast<String, dynamic>();
    return const {};
  }

  dynamic _crypto(String op, dynamic args) {
    final payload = _asMap(args);
    switch (op) {
      case 'md5':
        final data = payload['data'];
        if (data is String) return LxCrypto.md5Bytes(base64.decode(data));
        final text = payload['text'];
        if (text is String) return LxCrypto.md5Hex(text);
        if (args is List && args.isNotEmpty) {
          return LxCrypto.md5Hex('${args.first}');
        }
        return LxCrypto.md5Hex('$args');
      case 'sha1':
        final data = payload['data'];
        if (data is String) return LxCrypto.sha1Bytes(base64.decode(data));
        final text = payload['text'];
        if (text is String) return LxCrypto.sha1Hex(text);
        if (args is List && args.isNotEmpty) {
          return LxCrypto.sha1Hex('${args.first}');
        }
        return LxCrypto.sha1Hex('$args');
      case 'aesEncrypt':
        return LxCrypto.aesEncryptBase64(
          dataB64: '${payload['data'] ?? ''}',
          mode: '${payload['mode'] ?? 'aes-128-cbc'}',
          keyB64: '${payload['key'] ?? ''}',
          ivB64: '${payload['iv'] ?? ''}',
        );
      case 'aesDecrypt':
        return LxCrypto.aesDecryptBase64(
          dataB64: '${payload['data'] ?? ''}',
          mode: '${payload['mode'] ?? 'aes-128-cbc'}',
          keyB64: '${payload['key'] ?? ''}',
          ivB64: '${payload['iv'] ?? ''}',
        );
      case 'rsaEncrypt':
        return LxCrypto.rsaEncryptBase64(
          dataB64: '${payload['data'] ?? ''}',
          key: '${payload['key'] ?? ''}',
        );
      case 'randomBytes':
        final size = ((payload['size'] as num?)?.toInt() ?? 16).clamp(1, 4096);
        final bytes = List<int>.generate(
          size,
          (_) => Random.secure().nextInt(256),
        );
        return base64Encode(bytes);
      case 'heDecode':
        final input = args is List && args.isNotEmpty
            ? '${args.first}'
            : '${payload['input'] ?? payload['text'] ?? args ?? ''}';
        if (!input.contains('&')) return input;
        final escaped = input.replaceAll('<', '&lt;').replaceAll('>', '&gt;');
        return html_parser.parseFragment(escaped).text ?? '';
      default:
        throw _BridgeException('UNSUPPORTED', '未知加密操作：$op');
    }
  }

  dynamic _zlib(String op, dynamic args) {
    final payload = _asMap(args);
    try {
      final data = base64Decode('${payload['data'] ?? ''}');
      List<int> out;
      if (op == 'inflate') {
        final isGzip = data.length >= 2 && data[0] == 0x1f && data[1] == 0x8b;
        out = isGzip ? gzip.decode(data) : zlib.decode(data);
      } else if (op == 'deflate') {
        out = zlib.encode(data);
      } else {
        throw _BridgeException('UNSUPPORTED', '未知 zlib 操作：$op');
      }
      return base64Encode(out);
    } on _BridgeException {
      rethrow;
    } catch (e) {
      throw _BridgeException('ZLIB_ERROR', '$e');
    }
  }

  dynamic _storage(int engineId, String op, dynamic args) {
    final payload = _asMap(args);
    final ctx = _contexts[engineId];
    if (ctx == null) {
      throw _BridgeException('STORAGE_ERROR', '引擎未注册存储上下文');
    }
    try {
      final storage = ctx.storage(onWarn: (_) {});
      if (storage == null) {
        throw const PluginStorageException('当前插件未启用持久化存储');
      }
      switch (op) {
        case 'get':
          final key = _storageKey(payload);
          if (!storage.has(key)) return null;
          return storage.get(key);
        case 'set':
          final key = _storageKey(payload);
          if (!payload.containsKey('value')) {
            throw const PluginStorageException('value 必须是 JSON 可序列化值');
          }
          storage.set(key, payload['value']);
          return null;
        case 'remove':
          return storage.remove(_storageKey(payload));
        case 'keys':
          return storage.keys();
        case 'clear':
          storage.clear();
          return null;
        default:
          throw PluginStorageException('未知存储操作：$op');
      }
    } on PluginStorageException catch (e) {
      throw _BridgeException('STORAGE_ERROR', e.message);
    } catch (e) {
      throw _BridgeException('STORAGE_ERROR', '存储操作失败：$e');
    }
  }

  String _storageKey(Map<String, dynamic> payload) {
    final key = payload['key'];
    if (key is! String) {
      throw const PluginStorageException('key 必须是字符串');
    }
    return key;
  }

  Future<dynamic> _xhr(int engineId, String op, dynamic args) async {
    final payload = _asMap(args);
    final ctx = _contexts[engineId];
    if (op == 'abort') {
      final id = _toInt(payload['id']);
      if (id != null && ctx != null) ctx.abortedXhr.add(id);
      return true;
    }
    if (op != 'send') {
      throw _BridgeException('UNSUPPORTED', '未知 XHR 操作：$op');
    }
    final idRequest = _toInt(payload['id']) ?? 0;
    if (ctx != null && ctx.abortedXhr.contains(idRequest)) {
      throw _BridgeException('ABORTED', '请求已取消');
    }
    final method = '${payload['method'] ?? 'get'}';
    final url = '${payload['url'] ?? ''}';
    final headersList = payload['headers'];
    final headers = <String, String>{};
    if (headersList is List) {
      for (final header in headersList) {
        if (header is List && header.length >= 2) {
          headers['${header[0]}'] = '${header[1]}';
        }
      }
    }
    final bodyArg = payload['body'];
    String? body;
    List<dynamic>? formData;
    List<int>? bodyBytes;
    if (bodyArg is List) {
      formData = bodyArg;
    } else if (bodyArg is Map && bodyArg['__b64'] is String) {
      bodyBytes = base64Decode(bodyArg['__b64'] as String);
    } else if (bodyArg != null) {
      body = '$bodyArg';
    }
    final timeoutMs = _toInt(payload['timeoutMs']);
    final redirect = '${payload['redirect'] ?? 'follow'}';
    final call = XhrPendingCall(
      idRequest: idRequest,
      method: method,
      url: url,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
      followRedirects: redirect != 'manual',
      formData: formData,
      bodyBytes: bodyBytes,
    );
    try {
      final callTimeout = (timeoutMs != null && timeoutMs > 0)
          ? Duration(milliseconds: timeoutMs)
          : const Duration(seconds: 30);
      final response = await executeXhrRequest(call).timeout(callTimeout);
      if (ctx != null && ctx.abortedXhr.contains(idRequest)) {
        ctx.abortedXhr.remove(idRequest);
        throw _BridgeException('ABORTED', '请求已取消');
      }
      var responseText = decodeXhrText(
        response.bodyBytes,
        response.headers['content-type']?.first,
      );
      try {
        responseText = jsonEncode(json.decode(responseText));
      } on Exception {
        // 非 JSON 响应保持原样。
      }
      final info = XhtmlHttpResponseInfo(
        statusCode: response.statusCode,
        statusText: response.reasonPhrase,
        url: response.url,
        bodyB64: base64.encode(response.bodyBytes),
      );
      response.headers.forEach((name, values) {
        for (final value in values) {
          info.addResponseHeaders(name, value);
        }
      });
      return {
        'responseInfo': info.toJson(),
        'responseText': responseText,
        'error': null,
      };
    } on TimeoutException {
      throw _BridgeException('TIMEOUT', 'timeout');
    } on _BridgeException {
      rethrow;
    } catch (e) {
      throw _BridgeException('NETWORK', '$e');
    }
  }

  int? _toInt(dynamic v) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }
}
