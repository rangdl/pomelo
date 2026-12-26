import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/platform/multicast_lock.dart';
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
  bool _listeningMulticastLock = false;
  final Map<String, Future<DlnaDevice?>> _describing = {};

  /// 设备描述缓存（成功与失败都缓存）：NOTIFY 的每个 service 都会各发一条，
  /// 同一个 LOCATION 不能在短时间内反复拉 XML。
  final Map<String, _CachedDescription> _descriptionCache = {};

  /// 描述缓存有效期。
  static const Duration _descriptionCacheTtl = Duration(seconds: 45);

  /// 正在监听 NOTIFY 时为 true。
  bool get listening => _notifySub != null;

  @override
  DlnaDiscoveryState build() {
    ref.onDispose(() {
      _disposed = true;
      final sub = _notifySub;
      _notifySub = null;
      unawaited(sub?.cancel());
      if (_listeningMulticastLock) {
        _listeningMulticastLock = false;
        unawaited(MulticastLock.release());
      }
    });
    return const DlnaDiscoveryState();
  }

  /// 主动扫描一次局域网内的 MediaRenderer。
  ///
  /// 用 `ST: ssdp:all` 搜索而不是只搜 `MediaRenderer:1`：很多电视/音箱
  /// 只响应 `ssdp:all`（回的是 `upnp:rootdevice` 或 uuid），若只搜
  /// MediaRenderer 会直接搜不到。所以先收全部响应，拉描述后再按设备类型
  /// 与服务（AVTransport）筛选。
  ///
  /// [timeout] 是等待 SSDP 响应的时间；[includeUnavailable] 为 true 时保留
  /// 之前离线但现在未响应的设备（默认只展示本次发现且可用的设备）。
  Future<void> scan({
    Duration timeout = const Duration(seconds: 3),
    bool includeUnavailable = false,
  }) async {
    if (state.scanning) return;
    state = state.copyWith(scanning: true, clearError: true);
    final scanStarted = DateTime.now();
    await MulticastLock.acquire();
    try {
      if (_disposed) return;
      final iface = await _pickInterface();
      if (_disposed) return;
      final results = await _ssdp.search(
        timeout: timeout,
        bindAddress: iface?.address,
        searchTargetOverride: ssdpAllSearchTarget,
      );
      if (_disposed) return;
      final devices = <String, DlnaDevice>{};
      // 扫描期间通过 NOTIFY 刚发现的设备要保留，不要被本次搜索结果覆盖掉。
      for (final d in state.devices) {
        if (d.available) {
          final seen = d.lastSeenAt;
          if (seen != null && seen.isAfter(scanStarted)) devices[d.udn] = d;
        } else if (includeUnavailable) {
          devices[d.udn] = d;
        }
      }
      // 拉描述后再按设备类型/AVTransport 筛选：ssdp:all 的 ST 可能是
      // upnp:rootdevice，不能只看 SSDP 头就过滤。
      final described = await Future.wait(results.map(_describeOnce));
      if (_disposed) return;
      var sawRenderer = false;
      for (final device in described) {
        if (device == null) continue;
        if (!device.isMediaRenderer) continue;
        sawRenderer = true;
        if (device.avTransport == null) continue;
        devices[device.udn] = device;
      }
      if (_disposed) return;
      final list = devices.values.toList()..sort(_newestFirst);
      // 只有确实有 MediaRenderer 响应、但描述失败或缺少 AVTransport 时才报错；
      // ssdp:all 会收到路由器等非渲染器响应，不能拿它们当错误。
      final hadRenderer = sawRenderer || results.any((r) => r.isMediaRenderer);
      state = DlnaDiscoveryState(
        devices: list,
        scanning: false,
        error: list.isEmpty && hadRenderer
            ? '发现到的设备缺少 AVTransport 服务或无法读取设备描述'
            : null,
      );
      AppLogger.instance.info(
        LogModule.playback,
        'DLNA 扫描完成',
        fields: {
          'responders': '${results.length}',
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
    } finally {
      await MulticastLock.release();
    }
  }

  /// 开始监听 SSDP NOTIFY（设备上线/下线）。
  Future<void> startListening() async {
    if (_notifySub != null || _disposed) return;
    await MulticastLock.acquire();
    _listeningMulticastLock = true;
    try {
      if (_disposed) {
        await _releaseListeningLock();
        return;
      }
      final iface = await _pickInterface();
      if (_disposed) {
        await _releaseListeningLock();
        return;
      }
      final sub = await _ssdp.listen(
        multicastInterface: iface?.native,
        onAlive: _onAlive,
        onByeBye: _onByeBye,
      );
      if (_disposed) {
        // listen 期间用户已离开页面：立即关掉刚建出的 1900 socket 并释放锁。
        await sub.cancel();
        await _releaseListeningLock();
        return;
      }
      _notifySub = sub;
    } catch (e) {
      await _releaseListeningLock();
      if (_disposed) return;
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
    await _releaseListeningLock();
  }

  Future<void> _releaseListeningLock() async {
    if (!_listeningMulticastLock) return;
    _listeningMulticastLock = false;
    await MulticastLock.release();
  }

  void _onAlive(SsdpSearchResult result) {
    // 不按 SSDP 头的 ST 预过滤：NOTIFY 可能是 upnp:rootdevice / uuid，
    // 设备是否为 MediaRenderer 要靠拉描述后的 deviceType 判定。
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
        if (d.udn == udn)
          (changed = true, d.copyWith(available: false)).$2
        else
          d,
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
    if (_disposed) return Future.value(null);
    final key = result.location.toString();
    final now = DateTime.now();
    final cached = _descriptionCache[key];
    if (cached != null && cached.expiresAt.isAfter(now)) {
      final device = cached.device;
      if (device == null) return Future.value(null);
      return Future.value(
        device.copyWith(lastSeenAt: result.receivedAt ?? now, available: true),
      );
    }
    final existing = _describing[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final device = await _descriptions.fetchDeviceDescription(key);
        _rememberDescription(key, device);
        if (_disposed) return null;
        return device.copyWith(
          lastSeenAt: result.receivedAt ?? DateTime.now(),
          available: true,
        );
      } catch (e) {
        _rememberDescription(key, null);
        if (_disposed) return null;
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

  /// 写入描述缓存（成功存设备，失败存 null 同样跳过后续请求）。
  void _rememberDescription(String key, DlnaDevice? device) {
    final now = DateTime.now();
    // 顺手清掉过期条目，避免长时间监听时缓存无限增长。
    _descriptionCache.removeWhere((_, entry) => !entry.expiresAt.isAfter(now));
    _descriptionCache[key] = _CachedDescription(
      device,
      now.add(_descriptionCacheTtl),
    );
  }

  Future<DlnaNetworkInterface?> _pickInterface() async {
    try {
      return selectPreferredLanInterface(
        await listDlnaNetworkInterfaces(lister: networkLister),
      );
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

/// 设备描述缓存条目；[device] 为 null 表示上次拉取失败（同样在 TTL 内跳过）。
class _CachedDescription {
  const _CachedDescription(this.device, this.expiresAt);

  final DlnaDevice? device;
  final DateTime expiresAt;
}

/// 全局发现控制器 provider（自动释放，离开页面后停止监听）。
final dlnaDiscoveryProvider =
    NotifierProvider.autoDispose<DlnaDiscoveryController, DlnaDiscoveryState>(
      DlnaDiscoveryController.new,
    );
