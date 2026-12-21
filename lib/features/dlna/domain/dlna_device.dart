/// DLNA / UPnP AV 设备与服务模型。
///
/// 全部为不可变值对象；URL 字段在构造时就已绝对化，调用方无需再拼接。
library;

/// 设备类型常量。
class DlnaDeviceType {
  DlnaDeviceType._();

  /// 媒体渲染器（音箱、电视、播放盒等）。
  static const String mediaRenderer =
      'urn:schemas-upnp-org:device:MediaRenderer:1';

  /// 媒体服务器。
  static const String mediaServer = 'urn:schemas-upnp-org:device:MediaServer:1';

  /// 设备类型的版本前缀（去掉版本号后的部分）。
  static const String mediaRendererPrefix =
      'urn:schemas-upnp-org:device:MediaRenderer:';

  /// 判断 [deviceType] 是否属于 MediaRenderer 家族（任意版本）。
  static bool isMediaRenderer(String? deviceType) {
    if (deviceType == null) return false;
    return deviceType == mediaRenderer ||
        deviceType.startsWith(mediaRendererPrefix) ||
        deviceType.contains(':device:MediaRenderer');
  }
}

/// 服务类型常量。
class DlnaServiceType {
  DlnaServiceType._();

  /// 传输控制服务（播放、暂停、Seek、曲目信息）。
  static const String avTransport =
      'urn:schemas-upnp-org:service:AVTransport:1';

  /// 渲染控制服务（音量、静音）。
  static const String renderingControl =
      'urn:schemas-upnp-org:service:RenderingControl:1';

  /// 连接管理服务。
  static const String connectionManager =
      'urn:schemas-upnp-org:service:ConnectionManager:1';
}

/// 设备上的一个 UPnP 服务。
class DlnaService {
  const DlnaService({
    required this.serviceType,
    required this.serviceId,
    required this.controlUrl,
    this.eventSubUrl,
    this.scpdUrl,
  });

  /// 例如 `urn:schemas-upnp-org:service:AVTransport:1`。
  final String serviceType;

  /// 例如 `urn:upnp-org:serviceId:AVTransport`。
  final String serviceId;

  /// SOAP 控制端点（绝对 URL）。
  final String controlUrl;

  /// GENA 事件订阅端点（绝对 URL）。
  final String? eventSubUrl;

  /// 服务描述 SCPD 地址（绝对 URL）。
  final String? scpdUrl;

  /// 服务类型的短名（最后一段冒号之前的部分），如 `AVTransport`。
  String get shortType {
    final parts = serviceType.split(':');
    if (parts.length >= 4) return parts[3];
    return serviceType;
  }

  /// 是否匹配给定服务类型家族（忽略版本号）。
  ///
  /// 例如设备返回 `AVTransport:2` 时，用 `AVTransport:1` 也能匹配。
  bool matchesFamily(String expectedType) {
    final expectedPrefix = _familyPrefix(expectedType);
    return serviceType == expectedType ||
        serviceType.startsWith('$expectedPrefix:');
  }

  static String _familyPrefix(String type) {
    final parts = type.split(':');
    if (parts.length >= 4 && int.tryParse(parts.last) != null) {
      return parts.sublist(0, parts.length - 1).join(':');
    }
    return type;
  }

  @override
  bool operator ==(Object other) =>
      other is DlnaService &&
      other.serviceType == serviceType &&
      other.serviceId == serviceId &&
      other.controlUrl == controlUrl &&
      other.eventSubUrl == eventSubUrl &&
      other.scpdUrl == scpdUrl;

  @override
  int get hashCode =>
      Object.hash(serviceType, serviceId, controlUrl, eventSubUrl, scpdUrl);

  @override
  String toString() => 'DlnaService($serviceType, $controlUrl)';
}

/// 局域网中发现或描述完成的 DLNA 设备。
class DlnaDevice {
  const DlnaDevice({
    required this.udn,
    required this.friendlyName,
    required this.deviceType,
    required this.location,
    this.manufacturer,
    this.modelName,
    this.services = const [],
    this.lastSeenAt,
    this.available = true,
  });

  /// 唯一设备名，通常形如 `uuid:xxxx`。
  final String udn;

  /// 用户可读名称。
  final String friendlyName;

  /// 设备类型 URN。
  final String deviceType;

  /// 设备描述 XML 的绝对 URL。
  final String location;

  final String? manufacturer;
  final String? modelName;

  /// 设备提供的服务列表。
  final List<DlnaService> services;

  /// 最近一次收到 SSDP 响应/NOTIFY 的时间（用于过期判断）。
  final DateTime? lastSeenAt;

  /// 当前是否可用（离线后置为 false）。
  final bool available;

  /// 是否为媒体渲染器。
  bool get isMediaRenderer => DlnaDeviceType.isMediaRenderer(deviceType);

  /// 设备描述的主机名。
  String? get host {
    final uri = Uri.tryParse(location);
    return uri?.host;
  }

  /// 设备描述的端口。
  int? get port {
    final uri = Uri.tryParse(location);
    if (uri == null) return null;
    if (uri.hasPort) return uri.port;
    return uri.scheme == 'https' ? 443 : 80;
  }

  /// 按服务类型家族查找服务。
  DlnaService? findService(String serviceType) {
    for (final service in services) {
      if (service.matchesFamily(serviceType)) return service;
    }
    return null;
  }

  /// AVTransport 服务。
  DlnaService? get avTransport => findService(DlnaServiceType.avTransport);

  /// RenderingControl 服务。
  DlnaService? get renderingControl =>
      findService(DlnaServiceType.renderingControl);

  DlnaDevice copyWith({
    String? udn,
    String? friendlyName,
    String? deviceType,
    String? location,
    String? manufacturer,
    String? modelName,
    List<DlnaService>? services,
    DateTime? lastSeenAt,
    bool? available,
  }) {
    return DlnaDevice(
      udn: udn ?? this.udn,
      friendlyName: friendlyName ?? this.friendlyName,
      deviceType: deviceType ?? this.deviceType,
      location: location ?? this.location,
      manufacturer: manufacturer ?? this.manufacturer,
      modelName: modelName ?? this.modelName,
      services: services ?? this.services,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      available: available ?? this.available,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DlnaDevice &&
      other.udn == udn &&
      other.friendlyName == friendlyName &&
      other.deviceType == deviceType &&
      other.location == location &&
      other.manufacturer == manufacturer &&
      other.modelName == modelName &&
      other.available == available &&
      _listEquals(other.services, services);

  @override
  int get hashCode => Object.hash(
    udn,
    friendlyName,
    deviceType,
    location,
    manufacturer,
    modelName,
    available,
    Object.hashAll(services),
  );

  @override
  String toString() => 'DlnaDevice($friendlyName, $udn, $location)';
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 把服务里的相对 URL 解析为绝对 URL。
///
/// - `http://...` 原样返回；
/// - `/path` 拼到 base 的 scheme+host+port；
/// - 相对路径按 base 的目录拼接并规范化 `..`；
/// - base 非法或输入为空时返回 null。
String? resolveDlnaUrl(String baseLocation, String? relative) {
  if (relative == null) return null;
  final trimmed = relative.trim();
  if (trimmed.isEmpty) return null;
  final direct = Uri.tryParse(trimmed);
  if (direct != null && direct.hasScheme) return direct.toString();
  final base = Uri.tryParse(baseLocation.trim());
  if (base == null || !base.hasScheme) return null;
  try {
    return base.resolve(trimmed).toString();
  } catch (_) {
    return null;
  }
}
