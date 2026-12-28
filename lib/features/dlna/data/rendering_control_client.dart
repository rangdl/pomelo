/// UPnP RenderingControl 服务客户端（SOAP 1.1）。
library;

import '../domain/dlna_device.dart';
import 'av_transport_client.dart';

/// 默认音频通道。
const String dlnaDefaultChannel = 'Master';

/// RenderingControl 服务客户端：音量与静音控制。
class RenderingControlClient {
  RenderingControlClient({
    required this.service,
    DlnaSoapClient? soapClient,
    Duration timeout = const Duration(seconds: 5),
  }) : _soap = soapClient ?? DlnaSoapClient(timeout: timeout);

  /// 设备描述中的 RenderingControl 服务。
  final DlnaService service;

  final DlnaSoapClient _soap;

  String get _serviceType => service.serviceType;

  /// 获取音量（0-100，具体范围由设备决定）。
  Future<int> getVolume({
    String channel = dlnaDefaultChannel,
    String instanceId = AvTransportClient.defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetVolume',
      arguments: {'InstanceID': instanceId, 'Channel': channel},
    );
    final value = int.tryParse(result['CurrentVolume'] ?? '');
    if (value == null) {
      throw StateError('GetVolume 响应缺少 CurrentVolume');
    }
    return value;
  }

  /// 设置音量。
  Future<void> setVolume(
    int volume, {
    String channel = dlnaDefaultChannel,
    String instanceId = AvTransportClient.defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'SetVolume',
      arguments: {
        'InstanceID': instanceId,
        'Channel': channel,
        'DesiredVolume': volume.toString(),
      },
    );
  }

  /// 获取静音状态。
  Future<bool> getMute({
    String channel = dlnaDefaultChannel,
    String instanceId = AvTransportClient.defaultInstanceId,
  }) async {
    final result = await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'GetMute',
      arguments: {'InstanceID': instanceId, 'Channel': channel},
    );
    return _parseBool(result['CurrentMute']);
  }

  /// 设置静音状态。
  Future<void> setMute(
    bool mute, {
    String channel = dlnaDefaultChannel,
    String instanceId = AvTransportClient.defaultInstanceId,
  }) async {
    await _soap.invoke(
      controlUrl: service.controlUrl,
      serviceType: _serviceType,
      action: 'SetMute',
      arguments: {
        'InstanceID': instanceId,
        'Channel': channel,
        'DesiredMute': mute ? '1' : '0',
      },
    );
  }

  void close() => _soap.close();
}

bool _parseBool(String? value) {
  if (value == null) return false;
  final lower = value.trim().toLowerCase();
  return lower == '1' || lower == 'true' || lower == 'yes';
}
