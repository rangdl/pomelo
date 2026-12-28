/// UPnP 设备描述（Device Description）与 SCPD 服务描述的获取与解析。
library;

import 'package:xml/xml.dart';

import '../domain/dlna_device.dart';
import '../domain/dlna_error.dart';
import 'dlna_network.dart';

/// SCPD 中的一个参数。
class ScpdArgument {
  const ScpdArgument({
    required this.name,
    required this.direction,
    this.relatedStateVariable,
  });

  /// 参数名。
  final String name;

  /// `in` 或 `out`。
  final String direction;

  /// 关联的状态变量名。
  final String? relatedStateVariable;

  bool get isInput => direction == 'in';
  bool get isOutput => direction == 'out';
}

/// SCPD 中的一个动作。
class ScpdAction {
  const ScpdAction({required this.name, this.arguments = const []});

  final String name;
  final List<ScpdArgument> arguments;

  /// 输入参数名列表（按声明顺序）。
  List<String> get inputArguments =>
      arguments.where((a) => a.isInput).map((a) => a.name).toList();

  /// 输出参数名列表（按声明顺序）。
  List<String> get outputArguments =>
      arguments.where((a) => a.isOutput).map((a) => a.name).toList();

  /// 是否包含指定名称的输入参数。
  bool hasInput(String name) =>
      arguments.any((a) => a.isInput && a.name == name);
}

/// 解析后的 SCPD 服务描述。
class ScpdDescription {
  const ScpdDescription({
    this.actions = const [],
    this.stateVariables = const [],
  });

  final List<ScpdAction> actions;
  final List<String> stateVariables;

  /// 按名称查找动作（大小写敏感，符合 UPnP 规范）。
  ScpdAction? findAction(String name) {
    for (final action in actions) {
      if (action.name == name) return action;
    }
    return null;
  }

  /// 是否支持指定动作。
  bool supports(String actionName) => findAction(actionName) != null;
}

/// 解析设备描述 XML。
///
/// 只解析顶层设备（`root.device`），不递归嵌入设备。
/// 缺少 UDN 或 friendlyName 时用空串兜底；location 必填。
DlnaDevice parseDeviceDescription(String xmlText, {required String location}) {
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (e) {
    throw DlnaParseException('设备描述 XML 解析失败：$e');
  }
  final root = document.rootElement;
  final deviceElement = _findChild(root, 'device');
  if (deviceElement == null) {
    throw const DlnaParseException('设备描述缺少 device 节点');
  }
  final friendlyName = _childText(deviceElement, 'friendlyName') ?? '';
  final udn = _childText(deviceElement, 'UDN') ?? '';
  final deviceType = _childText(deviceElement, 'deviceType') ?? '';
  final manufacturer = _childText(deviceElement, 'manufacturer');
  final modelName = _childText(deviceElement, 'modelName');

  final services = <DlnaService>[];
  final serviceList = _findChild(deviceElement, 'serviceList');
  if (serviceList != null) {
    for (final serviceElement in serviceList.childElements.where(
      (e) => e.name.local == 'service',
    )) {
      final serviceType = _childText(serviceElement, 'serviceType') ?? '';
      final serviceId = _childText(serviceElement, 'serviceId') ?? '';
      final controlRaw = _childText(serviceElement, 'controlURL');
      final eventRaw = _childText(serviceElement, 'eventSubURL');
      final scpdRaw = _childText(serviceElement, 'SCPDURL');
      final controlUrl = resolveDlnaUrl(location, controlRaw);
      if (serviceType.isEmpty || controlUrl == null) continue;
      services.add(
        DlnaService(
          serviceType: serviceType,
          serviceId: serviceId,
          controlUrl: controlUrl,
          eventSubUrl: resolveDlnaUrl(location, eventRaw),
          scpdUrl: resolveDlnaUrl(location, scpdRaw),
        ),
      );
    }
  }

  return DlnaDevice(
    udn: udn,
    friendlyName: friendlyName,
    deviceType: deviceType,
    location: location,
    manufacturer: manufacturer,
    modelName: modelName,
    services: services,
    lastSeenAt: DateTime.now(),
    available: true,
  );
}

/// 解析 SCPD XML，提取动作列表、参数与状态变量名。
ScpdDescription parseScpd(String xmlText) {
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (e) {
    throw DlnaParseException('SCPD XML 解析失败：$e');
  }
  final root = document.rootElement;
  final actions = <ScpdAction>[];
  final actionList = _findChild(root, 'actionList');
  if (actionList != null) {
    for (final actionElement in actionList.childElements.where(
      (e) => e.name.local == 'action',
    )) {
      final name = _childText(actionElement, 'name') ?? '';
      if (name.isEmpty) continue;
      final args = <ScpdArgument>[];
      final argumentList = _findChild(actionElement, 'argumentList');
      if (argumentList != null) {
        for (final argElement in argumentList.childElements.where(
          (e) => e.name.local == 'argument',
        )) {
          final argName = _childText(argElement, 'name') ?? '';
          if (argName.isEmpty) continue;
          args.add(
            ScpdArgument(
              name: argName,
              direction: (_childText(argElement, 'direction') ?? '')
                  .toLowerCase(),
              relatedStateVariable: _childText(
                argElement,
                'relatedStateVariable',
              ),
            ),
          );
        }
      }
      actions.add(ScpdAction(name: name, arguments: args));
    }
  }
  final variables = <String>[];
  final serviceStateTable = _findChild(root, 'serviceStateTable');
  if (serviceStateTable != null) {
    for (final varElement in serviceStateTable.childElements.where(
      (e) => e.name.local == 'stateVariable',
    )) {
      final name = _childText(varElement, 'name');
      if (name != null && name.isNotEmpty) variables.add(name);
    }
  }
  return ScpdDescription(actions: actions, stateVariables: variables);
}

/// 设备描述客户端：HTTP GET 描述 XML 并解析。
class DeviceDescriptionClient {
  DeviceDescriptionClient({
    DlnaHttpClient? httpClient,
    this.timeout = const Duration(seconds: 5),
  }) : _http = httpClient ?? DlnaHttpClient(timeout: timeout);

  final DlnaHttpClient _http;
  final Duration timeout;

  /// 拉取并解析设备描述。
  Future<DlnaDevice> fetchDeviceDescription(String location) async {
    final uri = Uri.tryParse(location);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw DlnaParseException('设备描述地址非法：$location');
    }
    final xmlText = await _http.getText(uri);
    return parseDeviceDescription(xmlText, location: location);
  }

  /// 拉取并解析指定服务的 SCPD。
  Future<ScpdDescription> fetchScpd(String scpdUrl) async {
    final uri = Uri.tryParse(scpdUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw DlnaParseException('SCPD 地址非法：$scpdUrl');
    }
    final xmlText = await _http.getText(uri);
    return parseScpd(xmlText);
  }

  void close() => _http.close();
}

XmlElement? _findChild(XmlElement parent, String localName) {
  for (final child in parent.childElements) {
    if (child.name.local == localName) return child;
  }
  return null;
}

String? _childText(XmlElement parent, String localName) {
  final element = _findChild(parent, localName);
  if (element == null) return null;
  final text = element.innerText.trim();
  return text.isEmpty ? null : text;
}
