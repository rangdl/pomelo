/// DLNA 网络工具：多网卡枚举、局域网地址选择、SOAPACTION 头与 XML 转义。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/dlna_error.dart';

export '../domain/didl_lite.dart' show escapeXml, escapeXmlAttribute;

/// 一个可用于 DLNA 的网络接口地址。
class DlnaNetworkInterface {
  const DlnaNetworkInterface({
    required this.name,
    required this.address,
    this.prefixLength,
    this.native,
  });

  /// 接口名，如 `eth0`、`en0`、`wlan0`。
  final String name;

  /// IPv4 地址。
  final InternetAddress address;

  /// 子网前缀长度（可选，部分平台不给）。
  final int? prefixLength;

  /// 系统枚举出的原始接口对象（用于 joinMulticast 指定网卡）。
  final NetworkInterface? native;

  /// 地址字符串。
  String get addressText => address.address;

  @override
  String toString() => 'DlnaNetworkInterface($name, $addressText)';
}

/// 判断 IPv4 地址是否属于 RFC1918 私有网段。
bool isPrivateIpv4(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return false;
  final octets = <int>[];
  for (final part in parts) {
    final v = int.tryParse(part);
    if (v == null || v < 0 || v > 255) return false;
    octets.add(v);
  }
  final a = octets[0];
  final b = octets[1];
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  return false;
}

/// 判断是否链路本地（169.254.0.0/16）地址。
bool isLinkLocalIpv4(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return false;
  final a = int.tryParse(parts[0]);
  final b = int.tryParse(parts[1]);
  return a == 169 && b == 254;
}

/// 是否为可用的局域网 IPv4 候选（排除回环、链路本地、组播）。
bool isUsableLanIpv4(InternetAddress address) {
  if (address.type != InternetAddressType.IPv4) return false;
  final text = address.address;
  if (address.isLoopback) return false;
  if (address.isMulticast) return false;
  if (isLinkLocalIpv4(text)) return false;
  return isPrivateIpv4(text);
}

/// 给候选接口排序，越靠前越优先。
///
/// 规则：
/// 1. 无线/以太网等常规网卡优先于虚拟网卡（docker/veth/vmnet/br-/tun/utun）
///    与蜂窝网卡（rmnet/ccmni/pdp，DLNA 设备都在局域网，走蜂窝必找不到）；
/// 2. 192.168.x.x 优先于 10.x，再优先于 172.16-31.x；
/// 3. 名字按字典序，保证结果稳定。
int compareLanCandidates(DlnaNetworkInterface a, DlnaNetworkInterface b) {
  final rankA = _interfaceRank(a.name);
  final rankB = _interfaceRank(b.name);
  if (rankA != rankB) return rankA.compareTo(rankB);
  final subnetA = _subnetRank(a.addressText);
  final subnetB = _subnetRank(b.addressText);
  if (subnetA != subnetB) return subnetA.compareTo(subnetB);
  final nameCmp = a.name.compareTo(b.name);
  if (nameCmp != 0) return nameCmp;
  return a.addressText.compareTo(b.addressText);
}

int _interfaceRank(String name) {
  final lower = name.toLowerCase();
  if (_looksVirtual(lower)) return 3;
  if (_looksCellular(lower)) return 2;
  if (_looksLan(lower)) return 0;
  return 1;
}

bool _looksLan(String lower) {
  const prefixes = ['wlan', 'wifi', 'eth', 'en', 'wl', 'ap'];
  for (final prefix in prefixes) {
    if (lower.startsWith(prefix)) return true;
  }
  return false;
}

bool _looksCellular(String lower) {
  const prefixes = ['rmnet', 'ccmni', 'pdp', 'wwan', 'clat', 'seth', 'v4-'];
  for (final prefix in prefixes) {
    if (lower.startsWith(prefix)) return true;
  }
  return false;
}

bool _looksVirtual(String name) {
  final lower = name.toLowerCase();
  const prefixes = [
    'docker',
    'veth',
    'virbr',
    'vmnet',
    'br-',
    'tun',
    'utun',
    'tap',
    'tailscale',
    'zt',
    'wg',
    'lo',
  ];
  for (final prefix in prefixes) {
    if (lower.startsWith(prefix)) return true;
  }
  return false;
}

int _subnetRank(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return 99;
  final a = int.tryParse(parts[0]);
  final b = int.tryParse(parts[1]);
  if (a == 192 && b == 168) return 0;
  if (a == 10) return 1;
  if (a == 172 && b != null && b >= 16 && b <= 31) return 2;
  return 3;
}

/// 从已枚举的接口中挑选最合适的局域网 IPv4 地址。
DlnaNetworkInterface? selectPreferredLanInterface(
  Iterable<DlnaNetworkInterface> interfaces,
) {
  final usable =
      interfaces
          .where((item) => isUsableLanIpv4(item.address))
          .where((item) => !_looksVirtual(item.name))
          .toList()
        ..sort(compareLanCandidates);
  if (usable.isEmpty) return null;
  return usable.first;
}

/// 枚举本机网络接口（仅 IPv4，排除回环）。
///
/// [lister] 可注入，返回已枚举的 [DlnaNetworkInterface] 列表，便于测试
/// 多网卡选择逻辑；默认实现调用 `NetworkInterface.list`。
Future<List<DlnaNetworkInterface>> listDlnaNetworkInterfaces({
  Future<List<DlnaNetworkInterface>> Function()? lister,
}) async {
  if (lister != null) return lister();
  final raw = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
  );
  final out = <DlnaNetworkInterface>[];
  for (final iface in raw) {
    for (final addr in iface.addresses) {
      if (addr.type != InternetAddressType.IPv4) continue;
      out.add(
        DlnaNetworkInterface(name: iface.name, address: addr, native: iface),
      );
    }
  }
  return out;
}

/// 获取本机首选的局域网 IPv4 地址；没有可用网卡时返回 null。
Future<InternetAddress?> pickLocalLanAddress({
  Future<List<DlnaNetworkInterface>> Function()? lister,
}) async {
  final interfaces = await listDlnaNetworkInterfaces(lister: lister);
  return selectPreferredLanInterface(interfaces)?.address;
}

/// 判断两个 IPv4 地址是否在同一 /[prefixLength] 子网。
bool isSameSubnet(String a, String b, int prefixLength) {
  final ipA = _ipv4ToInt(a);
  final ipB = _ipv4ToInt(b);
  if (ipA == null || ipB == null) return false;
  if (prefixLength <= 0) return true;
  if (prefixLength > 32) return false;
  final mask = prefixLength == 32
      ? 0xFFFFFFFF
      : (0xFFFFFFFF << (32 - prefixLength)) & 0xFFFFFFFF;
  return (ipA & mask) == (ipB & mask);
}

int? _ipv4ToInt(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return null;
  var value = 0;
  for (final part in parts) {
    final octet = int.tryParse(part);
    if (octet == null || octet < 0 || octet > 255) return null;
    value = (value << 8) | octet;
  }
  return value;
}

/// 构造 SOAPACTION 头的值（带引号，符合 UPnP 规范）。
String buildSoapActionHeader(String serviceType, String action) =>
    '"$serviceType#$action"';

/// 构造 SOAPACTION 头映射。
Map<String, String> buildSoapActionHeaders(String serviceType, String action) =>
    {'SOAPACTION': buildSoapActionHeader(serviceType, action)};

/// 创建 DLNA 用的 HTTP 客户端。
///
/// [timeout] 同时作为连接超时与空闲超时；[allowInvalidCertificate] 为 true 时
/// 接受自签名证书（部分旧设备使用 HTTPS 描述）。[factory] 可注入自定义构造。
HttpClient createDlnaHttpClient({
  Duration timeout = const Duration(seconds: 5),
  bool allowInvalidCertificate = false,
  SecurityContext? securityContext,
  HttpClient Function()? factory,
}) {
  final client = factory != null
      ? factory()
      : (securityContext != null
            ? HttpClient(context: securityContext)
            : HttpClient());
  client.connectionTimeout = timeout;
  client.idleTimeout = timeout;
  if (allowInvalidCertificate) {
    client.badCertificateCallback = (cert, host, port) => true;
  }
  return client;
}

/// HTTP 响应摘要。
class DlnaHttpResponse {
  const DlnaHttpResponse({
    required this.statusCode,
    required this.body,
    required this.headers,
    this.reasonPhrase,
  });

  final int statusCode;
  final String body;
  final Map<String, String> headers;
  final String? reasonPhrase;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;

  /// 读取大小写不敏感的响应头。
  String? header(String name) {
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return null;
  }
}

/// 轻量 HTTP 客户端封装，统一处理超时/离线/HTTP 错误映射。
class DlnaHttpClient {
  DlnaHttpClient({
    HttpClient? client,
    this.timeout = const Duration(seconds: 5),
    this.allowInvalidCertificate = false,
  }) : _client =
           client ??
           createDlnaHttpClient(
             timeout: timeout,
             allowInvalidCertificate: allowInvalidCertificate,
           );

  final HttpClient _client;
  final Duration timeout;
  final bool allowInvalidCertificate;

  /// 发送请求并读取完整响应体。
  ///
  /// [acceptedStatus] 之外的 2xx 以外状态码会抛出 [DlnaHttpException]。
  Future<DlnaHttpResponse> request({
    required String method,
    required Uri uri,
    Map<String, String> headers = const {},
    String? body,
    List<int>? acceptedStatus,
  }) async {
    try {
      final request = await _client.openUrl(method, uri).timeout(timeout);
      headers.forEach(request.headers.set);
      if (body != null) {
        final bytes = utf8.encode(body);
        request.headers.contentLength = bytes.length;
        request.add(bytes);
      } else if (method != 'GET' && method != 'HEAD') {
        request.headers.contentLength = 0;
      }
      final response = await request.close().timeout(timeout);
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name] = values.join(', ');
      });
      final result = DlnaHttpResponse(
        statusCode: response.statusCode,
        body: text,
        headers: responseHeaders,
        reasonPhrase: response.reasonPhrase,
      );
      final ok =
          result.isSuccess ||
          (acceptedStatus != null &&
              acceptedStatus.contains(result.statusCode));
      if (!ok) {
        throw DlnaHttpException(
          result.statusCode,
          'HTTP 请求失败（${result.statusCode}）',
          uri,
        );
      }
      return result;
    } on DlnaException {
      rethrow;
    } on TimeoutException {
      throw DlnaTimeoutException('请求 $uri 超时');
    } on SocketException catch (e) {
      throw DlnaDeviceOfflineException('无法连接设备：${e.message}');
    } on HttpException catch (e) {
      throw DlnaDeviceOfflineException('HTTP 连接异常：${e.message}');
    } on HandshakeException catch (e) {
      throw DlnaDeviceOfflineException('TLS 握手失败：${e.message}');
    }
  }

  /// GET 文本内容。
  Future<String> getText(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    final response = await request(method: 'GET', uri: uri, headers: headers);
    return response.body;
  }

  /// 关闭底层客户端。
  void close({bool force = false}) => _client.close(force: force);
}
