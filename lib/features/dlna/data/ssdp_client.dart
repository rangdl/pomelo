/// SSDP（Simple Service Discovery Protocol）发现客户端。
///
/// 使用 UDP 组播 `239.255.255.250:1900` 发送 M-SEARCH，监听单播响应与
/// 组播 NOTIFY；解析纯函数与 socket 工厂都可注入，便于离线单测。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/dlna_device.dart';

/// SSDP 组播地址。
const String ssdpMulticastAddress = '239.255.255.250';

/// SSDP 默认端口。
const int ssdpPort = 1900;

/// 默认搜索目标：MediaRenderer:1。
const String ssdpMediaRendererSearchTarget =
    'urn:schemas-upnp-org:device:MediaRenderer:1';

/// 默认搜索目标：所有设备。
const String ssdpAllSearchTarget = 'ssdp:all';

/// SSDP 消息类型。
enum SsdpMessageType { request, response, notify, unknown }

/// 解析后的 SSDP 文本消息。
class SsdpMessage {
  const SsdpMessage({
    required this.type,
    required this.startLine,
    required this.headers,
    this.method,
  });

  final SsdpMessageType type;
  final String startLine;

  /// 小写化后的头字段名到值的映射。
  final Map<String, String> headers;

  /// 请求方法（M-SEARCH / NOTIFY），响应为 null。
  final String? method;

  /// 读取头字段（大小写不敏感）。
  String? header(String name) => headers[name.toLowerCase()];

  /// 是否为 M-SEARCH 请求。
  bool get isSearchRequest =>
      type == SsdpMessageType.request && method == 'M-SEARCH';

  /// 是否为 ssdp:alive NOTIFY。
  bool get isAliveNotify {
    if (type != SsdpMessageType.notify) return false;
    final nts = header('nts')?.toLowerCase() ?? '';
    return nts == 'ssdp:alive';
  }

  /// 是否为 ssdp:byebye NOTIFY。
  bool get isByeByeNotify {
    if (type != SsdpMessageType.notify) return false;
    final nts = header('nts')?.toLowerCase() ?? '';
    return nts == 'ssdp:byebye';
  }
}

/// 解析一段原始 SSDP 文本。
///
/// 首行是 `M-SEARCH * HTTP/1.1`、`HTTP/1.1 200 OK` 或
/// `NOTIFY * HTTP/1.1`；后续每行是 `Name: value`。
/// 空文本或无法识别首行时返回 type 为 unknown 的消息。
SsdpMessage parseSsdpMessage(String raw) {
  final normalized = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final lines = normalized
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  final headers = <String, String>{};
  String? startLine;
  String? method;
  var type = SsdpMessageType.unknown;
  for (final line in lines) {
    if (startLine == null) {
      startLine = line;
      final upper = line.toUpperCase();
      if (upper.startsWith('M-SEARCH ')) {
        type = SsdpMessageType.request;
        method = 'M-SEARCH';
      } else if (upper.startsWith('NOTIFY ')) {
        type = SsdpMessageType.notify;
        method = 'NOTIFY';
      } else if (upper.startsWith('HTTP/')) {
        type = SsdpMessageType.response;
      }
      continue;
    }
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    final name = line.substring(0, colon).trim().toLowerCase();
    final value = line.substring(colon + 1).trim();
    headers[name] = value;
  }
  return SsdpMessage(
    type: type,
    startLine: startLine ?? '',
    headers: headers,
    method: method,
  );
}

/// 从 `CACHE-CONTROL: max-age=1800` 中解析最大存活秒数。
int parseSsdpMaxAge(String? cacheControl) {
  if (cacheControl == null) return 1800;
  final match = RegExp(
    r'max-age\s*=\s*(\d+)',
    caseSensitive: false,
  ).firstMatch(cacheControl);
  if (match == null) return 1800;
  final value = int.tryParse(match.group(1) ?? '');
  if (value == null || value <= 0) return 1800;
  return value;
}

/// 解析后的 SSDP 搜索结果。
class SsdpSearchResult {
  const SsdpSearchResult({
    required this.location,
    required this.usn,
    required this.st,
    required this.maxAgeSeconds,
    this.ext = true,
    this.sourceAddress,
    this.receivedAt,
  });

  /// 设备描述 XML 的绝对 URL。
  final Uri location;

  /// 唯一服务名，如 `uuid:xxx::urn:schemas-upnp-org:device:MediaRenderer:1`。
  final String usn;

  /// 搜索目标类型。
  final String st;

  /// 缓存最大存活秒数。
  final int maxAgeSeconds;

  final bool ext;

  /// 响应来源 IP（可能为 null）。
  final InternetAddress? sourceAddress;

  final DateTime? receivedAt;

  /// 提取 UDN（USN 中 `::` 之前的部分）。
  String get udn {
    final idx = usn.indexOf('::');
    return idx >= 0 ? usn.substring(0, idx) : usn;
  }

  /// 是否匹配 MediaRenderer 家族。
  bool get isMediaRenderer =>
      DlnaDeviceType.isMediaRenderer(st) ||
      usn.contains(':device:MediaRenderer:');
}

/// 解析一条 SSDP 响应（HTTP/1.1 200 OK 或 NOTIFY），返回搜索结果。
///
/// 缺少 LOCATION/USN/ST 或 LOCATION 不是合法绝对 URL 时返回 null。
/// NOTIFY 缺少 ST 时回退到 NT。
SsdpSearchResult? parseSsdpSearchResponse(
  String raw, {
  InternetAddress? sourceAddress,
  DateTime? receivedAt,
}) {
  final message = parseSsdpMessage(raw);
  if (message.type != SsdpMessageType.response &&
      message.type != SsdpMessageType.notify) {
    return null;
  }
  final locationText = message.header('location');
  if (locationText == null || locationText.isEmpty) return null;
  final location = Uri.tryParse(locationText);
  if (location == null || !location.hasScheme || location.host.isEmpty) {
    return null;
  }
  final usn = message.header('usn') ?? '';
  if (usn.isEmpty) return null;
  final st = message.header('st') ?? message.header('nt') ?? '';
  if (st.isEmpty) return null;
  final extText = message.header('ext');
  final ext =
      extText == null || extText.isEmpty || extText.toLowerCase() == 'true';
  final maxAge = parseSsdpMaxAge(message.header('cache-control'));
  return SsdpSearchResult(
    location: location,
    usn: usn,
    st: st,
    maxAgeSeconds: maxAge,
    ext: ext,
    sourceAddress: sourceAddress,
    receivedAt: receivedAt ?? DateTime.now(),
  );
}

/// 构造 M-SEARCH 请求文本。
String buildMSearchRequest({
  String searchTarget = ssdpMediaRendererSearchTarget,
  int mxSeconds = 2,
  String userAgent = 'Pomelo/1.0 UPnP/1.0 DLNADOC/1.50',
}) {
  final mx = mxSeconds.clamp(1, 5);
  return 'M-SEARCH * HTTP/1.1\r\n'
      'HOST: $ssdpMulticastAddress:$ssdpPort\r\n'
      'MAN: "ssdp:discover"\r\n'
      'MX: $mx\r\n'
      'ST: $searchTarget\r\n'
      'USER-AGENT: $userAgent\r\n'
      '\r\n';
}

/// 一个 UDP 数据报。
class SsdpDatagram {
  const SsdpDatagram({
    required this.data,
    required this.address,
    required this.port,
  });

  final List<int> data;
  final InternetAddress address;
  final int port;

  String get text => utf8.decode(data, allowMalformed: true);
}

/// SSDP 使用的 UDP socket 抽象，方便测试注入假实现。
abstract class SsdpSocket {
  /// 发送数据报到目标地址。
  void send(List<int> data, InternetAddress address, int port);

  /// 收到的数据报流。
  Stream<SsdpDatagram> get datagrams;

  /// 加入组播组（可选，默认实现为空）。
  void joinMulticast(InternetAddress group, {NetworkInterface? interface}) {}

  /// 关闭 socket。
  void close();
}

/// 基于 [RawDatagramSocket] 的真实实现。
class RawSsdpSocket implements SsdpSocket {
  RawSsdpSocket(this._socket) {
    _subscription = _socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = _socket.receive();
      if (datagram == null) return;
      _controller.add(
        SsdpDatagram(
          data: datagram.data,
          address: datagram.address,
          port: datagram.port,
        ),
      );
    });
  }

  final RawDatagramSocket _socket;
  final StreamController<SsdpDatagram> _controller =
      StreamController<SsdpDatagram>.broadcast();
  late final StreamSubscription<RawSocketEvent> _subscription;

  /// 绑定本地端口并创建 socket。
  static Future<RawSsdpSocket> bind({
    InternetAddress? address,
    int port = 0,
    bool reuseAddress = true,
    bool reusePort = false,
    int ttl = 4,
  }) async {
    final socket = await RawDatagramSocket.bind(
      address ?? InternetAddress.anyIPv4,
      port,
      reuseAddress: reuseAddress,
      reusePort: reusePort,
      ttl: ttl,
    );
    socket.multicastHops = ttl;
    return RawSsdpSocket(socket);
  }

  @override
  void send(List<int> data, InternetAddress address, int port) {
    _socket.send(data, address, port);
  }

  @override
  Stream<SsdpDatagram> get datagrams => _controller.stream;

  @override
  void joinMulticast(InternetAddress group, {NetworkInterface? interface}) {
    try {
      _socket.joinMulticast(group, interface);
    } catch (_) {
      // 部分平台/容器不支持组播加入，忽略即可，单播响应仍可用。
    }
  }

  @override
  void close() {
    _subscription.cancel();
    _socket.close();
    _controller.close();
  }
}

/// 创建 SSDP socket 的工厂函数。
typedef SsdpSocketFactory = Future<SsdpSocket> Function({
  InternetAddress? bindAddress,
  int port,
});

Future<SsdpSocket> defaultSsdpSocketFactory({
  InternetAddress? bindAddress,
  int port = 0,
}) async {
  return RawSsdpSocket.bind(address: bindAddress, port: port);
}

/// SSDP 发现客户端。
class SsdpClient {
  SsdpClient({
    SsdpSocketFactory? socketFactory,
    this.searchTarget = ssdpMediaRendererSearchTarget,
    this.userAgent = 'Pomelo/1.0 UPnP/1.0 DLNADOC/1.50',
    this.searchPort = ssdpPort,
  }) : _socketFactory = socketFactory ?? defaultSsdpSocketFactory;

  final SsdpSocketFactory _socketFactory;
  final String searchTarget;
  final String userAgent;
  final int searchPort;

  /// 发送 M-SEARCH 并在 [timeout] 内收集响应。
  ///
  /// 同一个 UDN 只保留最后一次结果；返回按 UDN 去重后的列表。
  Future<List<SsdpSearchResult>> search({
    Duration timeout = const Duration(seconds: 3),
    int mxSeconds = 2,
    String? searchTargetOverride,
    InternetAddress? bindAddress,
  }) async {
    SsdpSocket socket;
    try {
      socket = await _socketFactory(bindAddress: bindAddress, port: 0);
    } on SocketException {
      // 指定网卡地址绑不上（网卡刚切走/地址已失效）时退回通配地址，
      // 宁可走默认路由也不要直接报错。
      if (bindAddress == null) rethrow;
      socket = await _socketFactory(bindAddress: null, port: 0);
    }
    final results = <String, SsdpSearchResult>{};
    final completer = Completer<void>();
    late final StreamSubscription<SsdpDatagram> subscription;
    Timer? timer;
    subscription = socket.datagrams.listen((datagram) {
      final result = parseSsdpSearchResponse(
        datagram.text,
        sourceAddress: datagram.address,
        receivedAt: DateTime.now(),
      );
      if (result == null) return;
      final target = searchTargetOverride ?? searchTarget;
      if (target != ssdpAllSearchTarget && !_matchesTarget(result, target)) {
        return;
      }
      results[result.udn] = result;
    });
    final request = utf8.encode(
      buildMSearchRequest(
        searchTarget: searchTargetOverride ?? searchTarget,
        mxSeconds: mxSeconds,
        userAgent: userAgent,
      ),
    );
    try {
      socket.send(request, InternetAddress(ssdpMulticastAddress), searchPort);
      // 某些网络环境首次组播丢包，间隔重发一次。
      timer = Timer(const Duration(milliseconds: 500), () {
        if (!completer.isCompleted) {
          try {
            socket.send(
              request,
              InternetAddress(ssdpMulticastAddress),
              searchPort,
            );
          } catch (_) {
            // 发送失败交给超时流程处理。
          }
        }
      });
      await Future<void>.delayed(timeout);
      if (!completer.isCompleted) completer.complete();
    } finally {
      timer?.cancel();
      await subscription.cancel();
      socket.close();
    }
    return results.values.toList();
  }

  bool _matchesTarget(SsdpSearchResult result, String target) {
    if (result.st == target) return true;
    if (target == ssdpMediaRendererSearchTarget && result.isMediaRenderer) {
      return true;
    }
    return false;
  }

  /// 持续监听 NOTIFY 组播消息。
  ///
  /// 必须绑通配地址 `0.0.0.0`（anyIPv4）：绑到具体网卡的单播地址时，内核
  /// 不会把发往组播地址 239.255.255.250 的包递给这个 socket，NOTIFY 就
  /// 收不到。网卡选择交给 [multicastInterface]（joinMulticast 的 interface）。
  ///
  /// 返回的 [SsdpNotifySubscription] 可取消并关闭 socket。
  Future<SsdpNotifySubscription> listen({
    void Function(SsdpSearchResult result)? onAlive,
    void Function(String udn)? onByeBye,
    NetworkInterface? multicastInterface,
    bool joinMulticastGroup = true,
  }) async {
    final socket = await _socketFactory(
      bindAddress: InternetAddress.anyIPv4,
      port: searchPort,
    );
    if (joinMulticastGroup) {
      // 指定加入组播的网卡：多网卡/移动数据默认路由时避免加到错误接口上。
      socket.joinMulticast(
        InternetAddress(ssdpMulticastAddress),
        interface: multicastInterface,
      );
    }
    final subscription = socket.datagrams.listen((datagram) {
      final message = parseSsdpMessage(datagram.text);
      if (message.type != SsdpMessageType.notify) return;
      if (message.isByeByeNotify) {
        final usn = message.header('usn');
        if (usn != null && usn.isNotEmpty) {
          onByeBye?.call(_extractUdn(usn));
        }
        return;
      }
      if (!message.isAliveNotify) return;
      final result = parseSsdpSearchResponse(
        datagram.text,
        sourceAddress: datagram.address,
        receivedAt: DateTime.now(),
      );
      if (result == null) return;
      onAlive?.call(result);
    });
    return SsdpNotifySubscription(socket, subscription);
  }

  static String _extractUdn(String usn) {
    final idx = usn.indexOf('::');
    return idx >= 0 ? usn.substring(0, idx) : usn;
  }
}

/// 正在监听 NOTIFY 的订阅句柄。
class SsdpNotifySubscription {
  SsdpNotifySubscription(this._socket, this._subscription);

  final SsdpSocket _socket;
  final StreamSubscription<SsdpDatagram> _subscription;

  Future<void> cancel() async {
    await _subscription.cancel();
    _socket.close();
  }
}

/// 带过期时间的设备登记表。
///
/// 负责根据 SSDP 的 `CACHE-CONTROL: max-age` 与 `ssdp:byebye` 维护设备存活，
/// 供发现控制器周期清理过期设备并触发重新发现。
class SsdpDeviceTracker {
  SsdpDeviceTracker({
    DateTime Function()? clock,
    this.gracePeriod = const Duration(seconds: 0),
  }) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  /// 过期后额外宽限时间（避免边界抖动）。
  final Duration gracePeriod;

  final Map<String, _TrackedDevice> _devices = {};

  /// 当前未过期的设备 UDN 列表。
  List<String> get activeUdns => _devices.keys.toList(growable: false);

  /// 登记/刷新一个设备。
  void upsert(SsdpSearchResult result) {
    final now = result.receivedAt ?? _clock();
    final expiresAt = now.add(
      Duration(seconds: result.maxAgeSeconds) + gracePeriod,
    );
    _devices[result.udn] = _TrackedDevice(
      result: result,
      lastSeenAt: now,
      expiresAt: expiresAt,
    );
  }

  /// 处理 NOTIFY 中的设备刷新（等价于 upsert）。
  void markAlive(SsdpSearchResult result) => upsert(result);

  /// 处理 ssdp:byebye，立即移除设备。
  void markByeBye(String udn) {
    _devices.remove(_normalizeUdn(udn));
  }

  /// 查询设备是否仍在线。
  bool isActive(String udn) {
    final entry = _devices[_normalizeUdn(udn)];
    if (entry == null) return false;
    return !_clock().isAfter(entry.expiresAt);
  }

  /// 获取最近一次结果。
  SsdpSearchResult? latest(String udn) => _devices[_normalizeUdn(udn)]?.result;

  /// 移除已过期设备，返回被移除的 UDN 列表。
  List<String> pruneExpired() {
    final now = _clock();
    final expired = <String>[];
    _devices.removeWhere((udn, entry) {
      final isExpired = now.isAfter(entry.expiresAt);
      if (isExpired) expired.add(udn);
      return isExpired;
    });
    return expired;
  }

  /// 清空全部记录。
  void clear() => _devices.clear();

  static String _normalizeUdn(String usnOrUdn) {
    final idx = usnOrUdn.indexOf('::');
    return idx >= 0 ? usnOrUdn.substring(0, idx) : usnOrUdn;
  }
}

class _TrackedDevice {
  const _TrackedDevice({
    required this.result,
    required this.lastSeenAt,
    required this.expiresAt,
  });

  final SsdpSearchResult result;
  final DateTime lastSeenAt;
  final DateTime expiresAt;
}
