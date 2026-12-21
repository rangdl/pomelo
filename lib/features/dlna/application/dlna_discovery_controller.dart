import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../data/device_description.dart';
import '../data/dlna_network.dart';
import '../data/ssdp_client.dart';
import '../domain/dlna_device.dart';

/// 一次发现结果：设备列表 + 最近一次错误（有错误时为 null 列表也可展示）。
class DlnaDiscoveryState {
  const DlnaDiscoveryState({
    this.devices = const [],
    this.scanning = false,
    this.error,
  });

  /// 按 UDN 去重、最近一次见到时间倒序排列的渲染器列表。
  final List<DlnaDevice> devices;

  /// 是否正在扫描。
  final bool scanning;

  /// 最近一次扫描/描述获取的错误提示（面向用户的中文）；无错误为 null。
  final String? error;

  DlnaDiscoveryState copyWith({
    List<DlnaDevice>? devices,
    bool? scanning,
    String? error,
    bool clearError = false,
  }) {
    return DlnaDiscoveryState(
      devices: devices ?? this.devices,
      scanning: scanning ?? this.scanning,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// DLNA 渲染器发现控制器。
///
/// 组合 SSDP 搜索（`M-SEARCH`）、设备描述 XML 拉取与 NOTIFY 监听：
/// - [scan]：主动搜索一次，解析每个 `LOCATION` 对应的设备描述，只保留
///   带 AVTransport 服务的 MediaRenderer；
/// - [startListening] / [stopListening]：持续监听 `ssdp:alive` 与
///   `ssdp:byebye`，设备上线补充描述、下线标记不可用；
/// - 描述拉取并发去重，避免同一 `LOCATION` 同时被多次请求。
///
/// 所有网络依赖均可注入，便于用假 SSDP socket 与本地 HTTP 服务单测。
class DlnaDiscoveryController extends Notifier<DlnaDiscoveryState> {
  DlnaDiscoveryController({
    SsdpClient? ssdpClient,
    DeviceDescriptionClient? descriptionClient,
    this.networkLister,
  }) : _ssdp = ssdpClient ?? SsdpClient(),
       _descriptions = descriptionClient ?? DeviceDescriptionClient();

  final SsdpClient _ssdp;
  final DeviceDescriptionClient _descriptions;

  /// 注入的网络接口枚举函数（测试用）；默认走系统接口。
  final Future<List<DlnaNetworkInterface>> Function()? networkLister;

  SsdpNotifySubscription? _notifySub;
  bool _disposed = false;
  final Map<String, Future<DlnaDevice?>> _describing = {};

  /// 正在监听 NOTIFY 时为 true。
  bool get listening => _notifySub != null;

  @override
  DlnaDiscoveryState build() {
    ref.onDispose(() {
      _disposed = true;
      final sub = _notifySub;
      _notifySub = null;
      unawaited(sub?.cancel());
    });
    return const DlnaDiscoveryState();
  }

  /// 主动扫描一次局域网内的 MediaRenderer。
  ///
  /// [timeout] 是等待 SSDP 响应的时间；[includeUnavailable] 为 true 时保留
  /// 之前离线但现在未响应的设备（默认只展示本次发现且可用的设备）。
  Future<void> scan({
    Duration timeout = const Duration(seconds: 3),
    bool includeUnavailable = false,
  }) async {
    if (state.scanning) return;
    state = state.copyWith(scanning: true, clearError: true);
    try {
      final bindAddress = await _pickBindAddress();
      final results = await _ssdp.search(
        timeout: timeout,
        bindAddress: bindAddress,
      );
      final devices = <String, DlnaDevice>{};
      if (includeUnavailable) {
        for (final d in state.devices) {
          if (!d.available) devices[d.udn] = d;
        }
      }
      final renderers = results.where((r) => r.isMediaRenderer).toList();
      // 并发拉取设备描述；单个设备失败不影响其它设备。
      final described = await Future.wait(
        renderers.map((r) => _describeOnce(r)),
      );
      for (final device in described) {
        if (device == null) continue;
        if (!device.isMediaRenderer) continue;
        if (device.avTransport == null) continue;
        devices[device.udn] = device;
      }
      if (_disposed) return;
      final list = devices.values.toList()..sort(_newestFirst);
      state = DlnaDiscoveryState(
        devices: list,
        scanning: false,
        error: list.isEmpty && renderers.isNotEmpty
            ? '发现到的设备缺少 AVTransport 服务或无法读取设备描述'
            : null,
      );
      AppLogger.instance.info(
        LogModule.playback,
        'DLNA 扫描完成',
        fields: {
          'responders': '${results.length}',
          'renderers': '${renderers.length}',
          'devices': '${list.length}',
        },
      );
    } catch (e) {
      if (_disposed) return;
      final message = _describeError(e);
      state = state.copyWith(scanning: false, error: message);
      AppLogger.instance.warn(
        LogModule.playback,
        'DLNA 扫描失败',
        fields: {'kind': message},
        exception: e,
      );
    }
  }

  /// 开始监听 SSDP NOTIFY（设备上线/下线）。
  Future<void> startListening() async {
    if (_notifySub != null || _disposed) return;
    try {
      final bindAddress = await _pickBindAddress();
      _notifySub = await _ssdp.listen(
        bindAddress: bindAddress,
        onAlive: _onAlive,
        onByeBye: _onByeBye,
      );
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        'DLNA NOTIFY 监听启动失败',
        fields: {'kind': _describeError(e)},
        exception: e,
      );
    }
  }

  /// 停止监听 NOTIFY。
  Future<void> stopListening() async {
    final sub = _notifySub;
    _notifySub = null;
    await sub?.cancel();
  }

  void _onAlive(SsdpSearchResult result) {
    if (!result.isMediaRenderer) return;
    unawaited(() async {
      final device = await _describeOnce(result);
      if (device == null || _disposed) return;
      if (!device.isMediaRenderer || device.avTransport == null) return;
      _upsert(device);
    }());
  }

  void _onByeBye(String udn) {
    if (_disposed) return;
    var changed = false;
    final updated = [
      for (final d in state.devices)
        if (d.udn == udn) (changed = true, d.copyWith(available: false)).$2 else d,
    ];
    if (!changed) return;
    state = state.copyWith(devices: updated);
  }

  void _upsert(DlnaDevice device) {
    final byUdn = <String, DlnaDevice>{for (final d in state.devices) d.udn: d};
    byUdn[device.udn] = device;
    final list = byUdn.values.toList()..sort(_newestFirst);
    state = state.copyWith(devices: list, clearError: true);
  }

  Future<DlnaDevice?> _describeOnce(SsdpSearchResult result) {
    final key = result.location.toString();
    final existing = _describing[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final device = await _descriptions.fetchDeviceDescription(key);
        return device.copyWith(
          lastSeenAt: result.receivedAt ?? DateTime.now(),
          available: true,
        );
      } catch (e) {
        AppLogger.instance.debug(
          LogModule.playback,
          'DLNA 设备描述获取失败',
          fields: {'location': key, 'kind': _describeError(e)},
        );
        return null;
      } finally {
        _describing.remove(key);
      }
    }();
    _describing[key] = future;
    return future;
  }

  Future<InternetAddress?> _pickBindAddress() async {
    try {
      final iface = selectPreferredLanInterface(
        await listDlnaNetworkInterfaces(lister: networkLister),
      );
      return iface?.address;
    } catch (_) {
      return null;
    }
  }

  static int _newestFirst(DlnaDevice a, DlnaDevice b) {
    final ta = a.lastSeenAt?.millisecondsSinceEpoch ?? 0;
    final tb = b.lastSeenAt?.millisecondsSinceEpoch ?? 0;
    return tb.compareTo(ta);
  }

  static String _describeError(Object e) {
    final text = e.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }
}

/// 全局发现控制器 provider（自动释放，离开页面后停止监听）。
final dlnaDiscoveryProvider =
    NotifierProvider.autoDispose<DlnaDiscoveryController, DlnaDiscoveryState>(
      DlnaDiscoveryController.new,
    );
