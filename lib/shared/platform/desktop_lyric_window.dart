import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logging/app_logger.dart';

/// 桌面歌词窗口拖动后的位置（屏幕物理像素）。
class DesktopLyricBounds {
  const DesktopLyricBounds({required this.x, required this.y});

  final double x;
  final double y;
}

/// 桌面歌词独立窗口的宿主能力。
///
/// 抽象成接口是为了让歌词同步逻辑可以单测：真正创建 Win32 窗口的实现在
/// Windows runner（`desktop_lyric_bridge.cpp`），其它平台走空实现。
abstract interface class DesktopLyricWindowHost {
  /// 当前平台是否支持独立桌面歌词窗口。
  bool get isSupported;

  /// 显示窗口；[x] / [y] 是上次保存的窗口左上角（屏幕物理像素），
  /// 都为 null 时由原生侧放到主屏底部居中。
  Future<void> show({double? x, double? y});

  Future<void> hide();

  /// 更新窗口交互：锁定位置 / 鼠标穿透。
  Future<void> setOptions({required bool locked, required bool clickThrough});

  /// 下发整首歌词与样式（JSON，见 `DesktopLyricPayload`）。
  Future<void> setLyric(String payloadJson);

  /// 只更新播放位置（毫秒），高频调用，不走整首歌词序列化。
  Future<void> setPosition(Duration position);

  /// 用户拖动窗口结束后上报的新位置。
  Stream<DesktopLyricBounds> get boundsChanged;

  void dispose();
}

/// 非 Windows 平台的空实现：所有方法都是 no-op。
class UnsupportedDesktopLyricWindowHost implements DesktopLyricWindowHost {
  const UnsupportedDesktopLyricWindowHost();

  @override
  bool get isSupported => false;

  @override
  Future<void> show({double? x, double? y}) async {}

  @override
  Future<void> hide() async {}

  @override
  Future<void> setOptions({
    required bool locked,
    required bool clickThrough,
  }) async {}

  @override
  Future<void> setLyric(String payloadJson) async {}

  @override
  Future<void> setPosition(Duration position) async {}

  @override
  Stream<DesktopLyricBounds> get boundsChanged => const Stream.empty();

  @override
  void dispose() {}
}

/// 基于 MethodChannel 的实现（Windows runner 侧处理）。
class MethodChannelDesktopLyricWindowHost implements DesktopLyricWindowHost {
  MethodChannelDesktopLyricWindowHost({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('pomelo/desktop_lyric') {
    _channel.setMethodCallHandler(_handleCall);
  }

  final MethodChannel _channel;
  final StreamController<DesktopLyricBounds> _bounds =
      StreamController<DesktopLyricBounds>.broadcast();

  @override
  bool get isSupported => true;

  Future<Object?> _handleCall(MethodCall call) async {
    if (call.method == 'onBoundsChanged') {
      final args = call.arguments;
      if (args is Map) {
        final x = args['x'];
        final y = args['y'];
        if (x is num && y is num && !_bounds.isClosed) {
          _bounds.add(DesktopLyricBounds(x: x.toDouble(), y: y.toDouble()));
        }
      }
    }
    return null;
  }

  @override
  Future<void> show({double? x, double? y}) async {
    try {
      await _channel.invokeMethod<void>('show', {'x': ?x, 'y': ?y});
    } catch (e) {
      _logWarn('显示桌面歌词窗口失败', e);
    }
  }

  @override
  Future<void> hide() async {
    try {
      await _channel.invokeMethod<void>('hide');
    } catch (e) {
      _logWarn('隐藏桌面歌词窗口失败', e);
    }
  }

  @override
  Future<void> setOptions({
    required bool locked,
    required bool clickThrough,
  }) async {
    try {
      await _channel.invokeMethod<void>('setOptions', {
        'locked': locked,
        'clickThrough': clickThrough,
      });
    } catch (e) {
      _logWarn('设置桌面歌词窗口交互失败', e);
    }
  }

  @override
  Future<void> setLyric(String payloadJson) async {
    try {
      await _channel.invokeMethod<void>('setLyric', payloadJson);
    } catch (e) {
      _logWarn('下发桌面歌词数据失败', e);
    }
  }

  @override
  Future<void> setPosition(Duration position) async {
    try {
      await _channel.invokeMethod<void>('setPosition', position.inMilliseconds);
    } catch (e) {
      // 位置更新很频繁（每次进度事件一次），日志只在 debug 下记，避免刷屏。
      AppLogger.instance.debug(
        LogModule.playback,
        '更新桌面歌词进度失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  @override
  Stream<DesktopLyricBounds> get boundsChanged => _bounds.stream;

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    if (!_bounds.isClosed) _bounds.close();
  }

  void _logWarn(String message, Object error) {
    AppLogger.instance.warn(
      LogModule.playback,
      message,
      fields: {'kind': describeError(error)},
    );
  }
}

/// 当前平台的桌面歌词窗口宿主。
///
/// 只有 Windows 有实现（runner 侧 `desktop_lyric_bridge.cpp`）；
/// 其它平台返回空实现，调用方不需要判断 `Platform.isWindows`。
final desktopLyricWindowHostProvider = Provider<DesktopLyricWindowHost>((ref) {
  if (!Platform.isWindows) {
    return const UnsupportedDesktopLyricWindowHost();
  }
  final host = MethodChannelDesktopLyricWindowHost();
  ref.onDispose(host.dispose);
  return host;
});
