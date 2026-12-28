/// UPnP AVTransport 服务客户端（SOAP 1.1）。
///
/// 同时提供 SOAP Envelope 构造、响应解析与 UPnPError 解析等公共工具，
/// RenderingControl 客户端复用同一套实现。
library;

import 'package:xml/xml.dart';

import '../domain/didl_lite.dart';
import '../domain/dlna_device.dart';
import '../domain/dlna_error.dart';
import 'dlna_network.dart';

/// SOAP 信封命名空间。
const String soapEnvelopeNamespace =
    'http://schemas.xmlsoap.org/soap/envelope/';

/// UPnP 控制命名空间（SOAP Fault detail 中的 UPnPError）。
const String upnpControlNamespace = 'urn:schemas-upnp-org:control-1-0';

/// 构造 SOAP 1.1 请求体。
///
/// [arguments] 保持插入顺序，UPnP 对参数顺序敏感；值会自动做 XML 转义。
String buildSoapEnvelope({
  required String serviceType,
  required String action,
  required Map<String, String> arguments,
}) {
  final buffer = StringBuffer()
    ..write('<?xml version="1.0" encoding="utf-8"?>')
    ..write(
      '<s:Envelope xmlns:s="$soapEnvelopeNamespace" '
      's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">',
    )
    ..write('<s:Body>')
    ..write('<u:$action xmlns:u="${escapeXmlAttribute(serviceType)}">');
  arguments.forEach((name, value) {
    buffer.write('<$name>${escapeXml(value)}</$name>');
  });
  buffer
    ..write('</u:$action>')
    ..write('</s:Body>')
    ..write('</s:Envelope>');
  return buffer.toString();
}

/// 解析 SOAP 响应中指定动作的输出参数。
///
/// 找到 `*Response` 元素（按 localName 匹配，忽略前缀），把其直接子元素
/// 映射为 名称 -> 文本（已 trim）。找不到时返回空 Map。
Map<String, String> parseSoapResponseBody(String xmlText, String action) {
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (e) {
    throw DlnaParseException('SOAP 响应 XML 解析失败：$e');
  }
  final expected = '${action}Response';
  XmlElement? responseElement;
  for (final element in document.descendants.whereType<XmlElement>()) {
    final local = element.name.local;
    if (local == expected) {
      responseElement = element;
      break;
    }
  }
  if (responseElement == null) {
    // 兜底：任意以 Response 结尾的元素。
    for (final element in document.descendants.whereType<XmlElement>()) {
      if (element.name.local.endsWith('Response')) {
        responseElement = element;
        break;
      }
    }
  }
  if (responseElement == null) return const {};
  final out = <String, String>{};
  for (final child in responseElement.childElements) {
    out[child.name.local] = child.innerText.trim();
  }
  return out;
}

/// 尝试从 SOAP Fault 响应中解析 UPnPError。
///
/// 不是 Fault 或缺少 errorCode 时返回 null。
DlnaUpnpException? parseSoapFault(String xmlText) {
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (_) {
    return null;
  }
  int? errorCode;
  String? errorDescription;
  for (final element in document.descendants.whereType<XmlElement>()) {
    final local = element.name.local;
    if (local == 'errorCode') {
      errorCode = int.tryParse(element.innerText.trim());
    } else if (local == 'errorDescription') {
      final text = element.innerText.trim();
      if (text.isNotEmpty) errorDescription = text;
    }
  }
  if (errorCode == null) return null;
  return DlnaUpnpException(errorCode, description: errorDescription);
}

/// SOAP 调用结果：输出参数与原始响应。
class DlnaSoapResult {
  const DlnaSoapResult({required this.outputs, required this.rawBody});

  final Map<String, String> outputs;
  final String rawBody;

  String? operator [](String name) => outputs[name];
}

/// 通用 SOAP 1.1 调用器。
class DlnaSoapClient {
  DlnaSoapClient({
    DlnaHttpClient? httpClient,
    Duration timeout = const Duration(seconds: 5),
  }) : _http = httpClient ?? DlnaHttpClient(timeout: timeout);

  final DlnaHttpClient _http;

  /// 向 [controlUrl] 发起 SOAP 动作调用。
  Future<DlnaSoapResult> invoke({
    required String controlUrl,
    required String serviceType,
    required String action,
    Map<String, String> arguments = const {},
  }) async {
    final uri = Uri.tryParse(controlUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw DlnaParseException('SOAP 控制地址非法：$controlUrl');
    }
    final body = buildSoapEnvelope(
      serviceType: serviceType,
      action: action,
      arguments: arguments,
    );
    final headers = <String, String>{
      'Content-Type': 'text/xml; charset="utf-8"',
      ...buildSoapActionHeaders(serviceType, action),
    };
    final response = await _http.request(
      method: 'POST',
      uri: uri,
      headers: headers,
      body: body,
      acceptedStatus: const [500],
    );
    if (!response.isSuccess) {
      final fault = parseSoapFault(response.body);
      if (fault != null) throw fault;
      throw DlnaHttpException(
        response.statusCode,
        'SOAP 调用 $action 失败（HTTP ${response.statusCode}）',
        uri,
      );
    }
    return DlnaSoapResult(
      outputs: parseSoapResponseBody(response.body, action),
      rawBody: response.body,
    );
  }

  void close() => _http.close();
}

/// AVTransport 播放状态常量。
class DlnaTransportState {
  DlnaTransportState._();

  static const String stopped = 'STOPPED';
  static const String playing = 'PLAYING';
  static const String paused = 'PAUSED_PLAYBACK';
  static const String transitioning = 'TRANSITIONING';
  static const String noMediaPresent = 'NO_MEDIA_PRESENT';
}

/// Seek 单位常量。
class DlnaSeekUnit {
  DlnaSeekUnit._();

  /// 相对时间 `H:MM:SS`。
  static const String relTime = 'REL_TIME';

  /// 绝对时间 `H:MM:SS`。
  static const String absTime = 'ABS_TIME';

  /// 曲目序号。
  static const String trackNr = 'TRACK_NR';
}

/// 播放模式常量。
class DlnaPlayMode {
  DlnaPlayMode._();

  static const String normal = 'NORMAL';
  static const String repeatOne = 'REPEAT_ONE';
  static const String repeatAll = 'REPEAT_ALL';
  static const String shuffle = 'SHUFFLE';
  static const String shuffleNoRepeat = 'SHUFFLE_NOREPEAT';
}

/// `GetTransportInfo` 结果。
class DlnaTransportInfo {
  const DlnaTransportInfo({
    required this.state,
    this.status = '',
    this.speed = '1',
  });

  final String state;
  final String status;
  final String speed;

  bool get isPlaying => state == DlnaTransportState.playing;
  bool get isPaused => state == DlnaTransportState.paused;
  bool get isStopped =>
      state == DlnaTransportState.stopped ||
      state == DlnaTransportState.noMediaPresent;
}

/// `GetPositionInfo` 结果。
class DlnaPositionInfo {
  const DlnaPositionInfo({
    this.track = 0,
    this.trackDuration,
    this.trackMetadata,
    this.trackUri,
    this.relTime,
    this.absTime,
    this.relCount = 0,
    this.absCount = 0,
  });

  final int track;
  final Duration? trackDuration;
  final String? trackMetadata;
  final String? trackUri;
  final Duration? relTime;
  final Duration? absTime;
  final int relCount;
  final int absCount;
}

/// `GetMediaInfo` 结果。
class DlnaMediaInfo {
  const DlnaMediaInfo({
    this.nrTracks = 0,
    this.mediaDuration,
    this.currentUri,
    this.currentUriMetadata,
    this.nextUri,
    this.nextUriMetadata,
    this.playMedium,
    this.recordMedium,
    this.writeStatus,
  });

  final int nrTracks;
  final Duration? mediaDuration;
  final String? currentUri;
  final String? currentUriMetadata;
  final String? nextUri;
  final String? nextUriMetadata;
  final String? playMedium;
  final String? recordMedium;
  final String? writeStatus;
}

/// `GetDeviceCapabilities` 结果。
class DlnaDeviceCapabilities {
  const DlnaDeviceCapabilities({
    this.playMedia = const [],
    this.recMedia = const [],
    this.recQualityModes = const [],
  });

  final List<String> playMedia;
  final List<String> recMedia;
  final List<String> recQualityModes;
}

/// `GetTransportSettings` 结果。
class DlnaTransportSettings {
  const DlnaTransportSettings({this.playMode, this.recQualityMode});

  final String? playMode;
  final String? recQualityMode;
}

/// AVTransport 服务客户端。
class AvTransportClient {
  AvTransportClient({
    required this.service,
    DlnaSoapClient? soapClient,
    DlnaHttpClient? httpClient,
    Duration timeout = const Duration(seconds: 5),
  }) : _soap =
           soapClient ??
           DlnaSoapClient(httpClient: httpClient, timeout: timeout);

  /// 设备描述中的 AVTransport 服务。
  final DlnaService service;

  final DlnaSoapClient _soap;

  String get _serviceType => service.serviceType;

  /// 默认实例 ID。
  static const String defaultInstanceId = '0';

  /// 设置当前媒体 URI 与 DIDL-Lite 元数据。
  Future<void> setAvTransportUri({
    required String uri,
    String metadata = '',
    String instanceId = defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'SetAVTransportURI',
      arguments: {
        'InstanceID': instanceId,
        'CurrentURI': uri,
        'CurrentURIMetaData': metadata,
      },
    );
  }

  /// 设置 URI 并生成 DIDL-Lite 元数据。
  Future<void> setAvTransportUriWithMetadata(
    DidlMetadata metadata, {
    String instanceId = defaultInstanceId,
  }) {
    return setAvTransportUri(
      uri: metadata.resourceUrl,
      metadata: buildDidlLite(metadata),
      instanceId: instanceId,
    );
  }

  /// 开始播放。[speed] 通常为 `1`。
  Future<void> play({
    String speed = '1',
    String instanceId = defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Play',
      arguments: {'InstanceID': instanceId, 'Speed': speed},
    );
  }

  /// 暂停。
  Future<void> pause({String instanceId = defaultInstanceId}) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Pause',
      arguments: {'InstanceID': instanceId},
    );
  }

  /// 停止。
  Future<void> stop({String instanceId = defaultInstanceId}) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Stop',
      arguments: {'InstanceID': instanceId},
    );
  }

  /// Seek 到目标位置。
  ///
  /// [unit] 见 [DlnaSeekUnit]；时间类目标格式为 `H:MM:SS`。
  Future<void> seek({
    required String unit,
    required String target,
    String instanceId = defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Seek',
      arguments: {'InstanceID': instanceId, 'Unit': unit, 'Target': target},
    );
  }

  /// 按时间 Seek（REL_TIME）。
  Future<void> seekToDuration(
    Duration position, {
    String instanceId = defaultInstanceId,
  }) {
    return seek(
      unit: DlnaSeekUnit.relTime,
      target: formatUpnpDuration(position),
      instanceId: instanceId,
    );
  }

  /// 下一首（协议动作；标准 AVTransport 可能未实现）。
  Future<void> next({String instanceId = defaultInstanceId}) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Next',
      arguments: {'InstanceID': instanceId},
    );
  }

  /// 上一首（协议动作；标准 AVTransport 可能未实现）。
  Future<void> previous({String instanceId = defaultInstanceId}) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'Previous',
      arguments: {'InstanceID': instanceId},
    );
  }

  /// 获取播放状态。
  Future<DlnaTransportInfo> getTransportInfo({
    String instanceId = defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetTransportInfo',
      arguments: {'InstanceID': instanceId},
    );
    return DlnaTransportInfo(
      state: result['CurrentTransportState'] ?? '',
      status: result['CurrentTransportStatus'] ?? '',
      speed: result['CurrentSpeed'] ?? '1',
    );
  }

  /// 获取播放位置与当前曲目信息。
  Future<DlnaPositionInfo> getPositionInfo({
    String instanceId = defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetPositionInfo',
      arguments: {'InstanceID': instanceId},
    );
    return DlnaPositionInfo(
      track: int.tryParse(result['Track'] ?? '') ?? 0,
      trackDuration: parseUpnpDuration(result['TrackDuration']),
      trackMetadata: _nonEmpty(result['TrackMetaData']),
      trackUri: _nonEmpty(result['TrackURI']),
      relTime: parseUpnpDuration(result['RelTime']),
      absTime: parseUpnpDuration(result['AbsTime']),
      relCount: int.tryParse(result['RelCount'] ?? '') ?? 0,
      absCount: int.tryParse(result['AbsCount'] ?? '') ?? 0,
    );
  }

  /// 获取当前媒体信息。
  Future<DlnaMediaInfo> getMediaInfo({
    String instanceId = defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetMediaInfo',
      arguments: {'InstanceID': instanceId},
    );
    return DlnaMediaInfo(
      nrTracks: int.tryParse(result['NrTracks'] ?? '') ?? 0,
      mediaDuration: parseUpnpDuration(result['MediaDuration']),
      currentUri: _nonEmpty(result['CurrentURI']),
      currentUriMetadata: _nonEmpty(result['CurrentURIMetaData']),
      nextUri: _nonEmpty(result['NextURI']),
      nextUriMetadata: _nonEmpty(result['NextURIMetaData']),
      playMedium: _nonEmpty(result['PlayMedium']),
      recordMedium: _nonEmpty(result['RecordMedium']),
      writeStatus: _nonEmpty(result['WriteStatus']),
    );
  }

  /// 获取设备能力。
  Future<DlnaDeviceCapabilities> getDeviceCapabilities({
    String instanceId = defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetDeviceCapabilities',
      arguments: {'InstanceID': instanceId},
    );
    return DlnaDeviceCapabilities(
      playMedia: _splitCsv(result['PlayMedia']),
      recMedia: _splitCsv(result['RecMedia']),
      recQualityModes: _splitCsv(result['RecQualityModes']),
    );
  }

  /// 获取传输设置。
  Future<DlnaTransportSettings> getTransportSettings({
    String instanceId = defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetTransportSettings',
      arguments: {'InstanceID': instanceId},
    );
    return DlnaTransportSettings(
      playMode: _nonEmpty(result['PlayMode']),
      recQualityMode: _nonEmpty(result['RecQualityMode']),
    );
  }

  /// 设置播放模式。
  Future<void> setPlayMode({
    required String playMode,
    String instanceId = defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'SetPlayMode',
      arguments: {'InstanceID': instanceId, 'NewPlayMode': playMode},
    );
  }

  void close() => _soap.close();
}

String? _nonEmpty(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

List<String> _splitCsv(String? value) {
  if (value == null) return const [];
  return value
      .split(',')
      .map((item) => item.trim())
      .where((item) => item.isNotEmpty)
      .toList();
}
