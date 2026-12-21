/// GENA（General Event Notification Architecture）事件订阅客户端。
///
/// 负责 SUBSCRIBE / 续订 / UNSUBSCRIBE，启动本地回调 HTTP 服务接收
/// NOTIFY 通知，并解析 AVTransport / RenderingControl 的 LastChange XML。
/// 本地 HttpServer 工厂可注入，便于单测不依赖真实网络。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import '../domain/didl_lite.dart';
import '../domain/dlna_error.dart';
import 'dlna_network.dart';

/// 解析后的 GENA 订阅信息。
class GenaSubscriptionInfo {
  const GenaSubscriptionInfo({
    required this.sid,
    this.timeoutSeconds,
    this.serviceType,
  });

  /// 订阅标识 `uuid:...`。
  final String sid;

  /// 服务端给出的超时秒数（`Second-1800` 或 `Second-infinite`）。
  /// 无限时返回 null。
  final int? timeoutSeconds;

  final String? serviceType;

  /// 实际续订间隔（取超时的一半，至少 30 秒）。
  Duration get renewInterval {
    final seconds = timeoutSeconds ?? 1800;
    final half = seconds ~/ 2;
    return Duration(seconds: half < 30 ? 30 : half);
  }
}

/// GENA NOTIFY 回调中解析出的事件。
class GenaEvent {
  const GenaEvent({
    required this.sid,
    required this.seq,
    required this.propertySet,
    this.serviceType,
  });

  final String sid;
  final int seq;

  /// 属性名 -> 值（例如 `LastChange` -> XML 字符串）。
  final Map<String, String> propertySet;

  final String? serviceType;

  /// 取出 LastChange XML 文本。
  String? get lastChange => propertySet['LastChange'];
}

/// 解析 GENA NOTIFY 请求体（`<e:propertyset>` XML）。
///
/// 非法 XML 返回空 Map；属性名支持带命名空间前缀（取 localName）。
Map<String, String> parseGenaPropertySet(String xmlText) {
  if (xmlText.trim().isEmpty) return const {};
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (_) {
    return const {};
  }
  final out = <String, String>{};
  for (final element in document.descendants.whereType<XmlElement>()) {
    if (element.name.local != 'property') continue;
    for (final child in element.childElements) {
      out[child.name.local] = child.innerText;
    }
  }
  return out;
}

/// 解析 `TIMEOUT` 头，如 `Second-1800`。
///
/// `Second-infinite`、缺失或非法值返回 null。
int? parseGenaTimeoutHeader(String? header) {
  if (header == null) return null;
  final trimmed = header.trim();
  final match = RegExp(
    r'^Second-(\d+)$',
    caseSensitive: false,
  ).firstMatch(trimmed);
  if (match == null) return null;
  final value = int.tryParse(match.group(1)!);
  if (value == null || value <= 0) return null;
  return value;
}

/// 解析 SUBSCRIBE 响应头。
GenaSubscriptionInfo parseSubscribeResponse(
  Map<String, String> headers, {
  String? serviceType,
}) {
  String? sid;
  String? timeout;
  headers.forEach((key, value) {
    switch (key.toLowerCase()) {
      case 'sid':
        sid = value.trim();
      case 'timeout':
        timeout = value.trim();
    }
  });
  if (sid == null || sid!.isEmpty) {
    throw const DlnaParseException('SUBSCRIBE 响应缺少 SID');
  }
  return GenaSubscriptionInfo(
    sid: sid!,
    timeoutSeconds: parseGenaTimeoutHeader(timeout),
    serviceType: serviceType,
  );
}

/// AVTransport LastChange 中解析出的状态。
class AvTransportLastChange {
  const AvTransportLastChange({
    this.transportState,
    this.transportStatus,
    this.currentTrackUri,
    this.currentTrackDuration,
    this.currentTrackMetadata,
    this.currentMediaDuration,
    this.volume,
    this.mute,
  });

  final String? transportState;
  final String? transportStatus;
  final String? currentTrackUri;
  final Duration? currentTrackDuration;
  final String? currentTrackMetadata;
  final Duration? currentMediaDuration;

  /// RenderingControl LastChange 中的音量。
  final int? volume;

  /// RenderingControl LastChange 中的静音。
  final bool? mute;
}

/// 解析 AVTransport / RenderingControl 的 LastChange XML。
///
/// 结构形如：
/// ```xml
/// <Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">
///   <InstanceID val="0">
///     <TransportState val="PLAYING"/>
///     ...
///   </InstanceID>
/// </Event>
/// ```
/// 非法 XML 返回空对象。
AvTransportLastChange parseLastChange(String? xmlText) {
  if (xmlText == null || xmlText.trim().isEmpty) {
    return const AvTransportLastChange();
  }
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (_) {
    return const AvTransportLastChange();
  }
  String? transportState;
  String? transportStatus;
  String? currentTrackUri;
  String? currentTrackMetadata;
  Duration? currentTrackDuration;
  Duration? currentMediaDuration;
  int? volume;
  bool? mute;
  for (final element in document.descendants.whereType<XmlElement>()) {
    final local = element.name.local;
    final value = element.getAttribute('val');
    if (value == null) continue;
    switch (local) {
      case 'TransportState':
        transportState ??= value;
      case 'TransportStatus':
        transportStatus ??= value;
      case 'CurrentTrackURI':
        currentTrackUri ??= value;
      case 'CurrentTrackMetaData':
      case 'CurrentTrackMetadata':
        currentTrackMetadata ??= value;
      case 'CurrentTrackDuration':
        currentTrackDuration ??= parseUpnpDuration(value);
      case 'CurrentMediaDuration':
        currentMediaDuration ??= parseUpnpDuration(value);
      case 'Volume':
        volume ??= int.tryParse(value);
      case 'Mute':
        final lower = value.toLowerCase();
        if (lower == '1' || lower == 'true') mute ??= true;
        if (lower == '0' || lower == 'false') mute ??= false;
    }
  }
  return AvTransportLastChange(
    transportState: transportState,
    transportStatus: transportStatus,
    currentTrackUri: currentTrackUri,
    currentTrackDuration: currentTrackDuration,
    currentTrackMetadata: currentTrackMetadata,
    currentMediaDuration: currentMediaDuration,
    volume: volume,
    mute: mute,
  );
}

/// 一条原始 NOTIFY 请求。
class GenaNotifyRequest {
  const GenaNotifyRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });

  final String method;
  final String uri;

  /// 小写化头名。
  final Map<String, String> headers;
  final String body;
}

/// 本地回调 HTTP 服务抽象。
abstract class GenaCallbackServer {
  /// 监听地址（用于拼 CALLBACK 的 URL）。
  InternetAddress get address;

  /// 监听端口。
  int get port;

  /// 收到的 NOTIFY 请求流。
  Stream<GenaNotifyRequest> get notifications;

  /// 关闭服务。
  Future<void> close();
}

/// 基于 [HttpServer] 的真实回调服务。
class HttpGenaCallbackServer implements GenaCallbackServer {
  HttpGenaCallbackServer._(this._server, this.path) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final String path;
  final StreamController<GenaNotifyRequest> _controller =
      StreamController<GenaNotifyRequest>.broadcast();

  @override
  InternetAddress get address => _server.address;

  @override
  int get port => _server.port;

  @override
  Stream<GenaNotifyRequest> get notifications => _controller.stream;

  static Future<HttpGenaCallbackServer> bind({
    InternetAddress? address,
    int port = 0,
    String path = '/dlna/notify',
  }) async {
    final server = await HttpServer.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    return HttpGenaCallbackServer._(server, path);
  }

  Future<void> _handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    if (request.method == 'NOTIFY') {
      _controller.add(
        GenaNotifyRequest(
          method: request.method,
          uri: request.uri.toString(),
          headers: headers,
          body: body,
        ),
      );
    }
    request.response.statusCode = HttpStatus.ok;
    await request.response.close();
  }

  @override
  Future<void> close() async {
    await _controller.close();
    await _server.close(force: true);
  }
}

/// 回调服务工厂。
typedef GenaCallbackServerFactory = Future<GenaCallbackServer> Function({
  InternetAddress? address,
  int port,
  String path,
});

Future<GenaCallbackServer> defaultGenaCallbackServerFactory({
  InternetAddress? address,
  int port = 0,
  String path = '/dlna/notify',
}) {
  return HttpGenaCallbackServer.bind(address: address, port: port, path: path);
}

/// GENA 客户端：管理一个服务的订阅生命周期。
class GenaClient {
  GenaClient({
    DlnaHttpClient? httpClient,
    Duration timeout = const Duration(seconds: 5),
    GenaCallbackServerFactory? serverFactory,
    this.callbackPath = '/dlna/notify',
  }) : _http = httpClient ?? DlnaHttpClient(timeout: timeout),
       _serverFactory = serverFactory ?? defaultGenaCallbackServerFactory;

  final DlnaHttpClient _http;
  final GenaCallbackServerFactory _serverFactory;
  final String callbackPath;

  GenaCallbackServer? _server;
  GenaSubscriptionInfo? _current;

  /// 当前订阅信息。
  GenaSubscriptionInfo? get current => _current;

  /// 启动本地回调服务（可指定监听地址/端口）。
  Future<void> startCallbackServer({
    InternetAddress? address,
    int port = 0,
  }) async {
    _server ??= await _serverFactory(
      address: address,
      port: port,
      path: callbackPath,
    );
  }

  /// 收到的事件流（回调服务未启动时为 null）。
  Stream<GenaNotifyRequest>? get notifications => _server?.notifications;

  /// 当前回调 URL。
  String? get callbackUrl {
    final server = _server;
    if (server == null) return null;
    return 'http://${server.address.address}:${server.port}$callbackPath';
  }

  /// 发起 SUBSCRIBE。
  ///
  /// [eventSubUrl] 为设备描述中的 eventSubURL；[callbackUrl] 为空时使用
  /// 本地回调服务地址。
  Future<GenaSubscriptionInfo> subscribe({
    required String eventSubUrl,
    String? callbackUrl,
    int timeoutSeconds = 1800,
  }) async {
    final url = callbackUrl ?? this.callbackUrl;
    if (url == null || url.isEmpty) {
      throw StateError('未启动回调服务且未提供 callbackUrl');
    }
    final uri = Uri.tryParse(eventSubUrl);
    if (uri == null || !uri.hasScheme) {
      throw DlnaParseException('事件订阅地址非法：$eventSubUrl');
    }
    final response = await _http.request(
      method: 'SUBSCRIBE',
      uri: uri,
      headers: {
        'CALLBACK': '<$url>',
        'NT': 'upnp:event',
        'TIMEOUT': 'Second-$timeoutSeconds',
      },
      acceptedStatus: const [200],
    );
    final info = parseSubscribeResponse(response.headers);
    _current = info;
    return info;
  }

  /// 续订现有订阅（带 SID、不带 NT/CALLBACK）。
  Future<GenaSubscriptionInfo> renew({
    required String eventSubUrl,
    required String sid,
    int timeoutSeconds = 1800,
  }) async {
    final uri = Uri.tryParse(eventSubUrl);
    if (uri == null || !uri.hasScheme) {
      throw DlnaParseException('事件订阅地址非法：$eventSubUrl');
    }
    final response = await _http.request(
      method: 'SUBSCRIBE',
      uri: uri,
      headers: {'SID': sid, 'TIMEOUT': 'Second-$timeoutSeconds'},
      acceptedStatus: const [200],
    );
    final info = parseSubscribeResponse(response.headers);
    _current = info;
    return info;
  }

  /// 取消订阅。
  Future<void> unsubscribe({
    required String eventSubUrl,
    required String sid,
  }) async {
    final uri = Uri.tryParse(eventSubUrl);
    if (uri == null || !uri.hasScheme) {
      throw DlnaParseException('事件订阅地址非法：$eventSubUrl');
    }
    await _http.request(
      method: 'UNSUBSCRIBE',
      uri: uri,
      headers: {'SID': sid},
      acceptedStatus: const [200],
    );
    if (_current?.sid == sid) _current = null;
  }

  /// 关闭回调服务与 HTTP 客户端。
  Future<void> close() async {
    final server = _server;
    _server = null;
    if (server != null) await server.close();
    _http.close();
  }
}
