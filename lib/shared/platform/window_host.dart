import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logging/app_logger.dart';

/// 宿主窗口能力（托盘、任务栏进度条等）。
///
/// 抽象成接口是为了让上层可单测：真正调 Win32 的部分只在 Windows 上生效，
/// 其它平台全部走 [UnsupportedWindowHost]，调用方不需要判断平台。
abstract interface class WindowHost {
  /// 当前平台是否支持这些能力。
  bool get isSupported;

  /// 设置任务栏进度条（0..1）。传 null 清除。
  ///
  /// 用于在任务栏图标上显示「正在加载 / 缓冲」这类进度。
  Future<void> setTaskbarProgress(double? progress);

  /// 关闭窗口时最小化到托盘而不是退出。
  Future<void> setCloseToTray(bool enabled);

  /// 托盘图标是否可见。
  Future<void> setTrayVisible(bool visible);
}

/// 非 Windows 平台的空实现：所有方法都是 no-op。
class UnsupportedWindowHost implements WindowHost {
  const UnsupportedWindowHost();

  @override
  bool get isSupported => false;

  @override
  Future<void> setTaskbarProgress(double? progress) async {}

  @override
  Future<void> setCloseToTray(bool enabled) async {}

  @override
  Future<void> setTrayVisible(bool visible) async {}
}

/// 基于 MethodChannel 的实现（Windows runner 侧处理）。
class MethodChannelWindowHost implements WindowHost {
  const MethodChannelWindowHost();

  static const MethodChannel _channel = MethodChannel('pomelo/window');

  @override
  bool get isSupported => true;

  @override
  Future<void> setTaskbarProgress(double? progress) async {
    // 进度是高频调用（缓冲时可能每秒多次），失败静默：任务栏进度条不可用
    // 不该影响播放，也不该刷日志。
    try {
      await _channel.invokeMethod<void>('setTaskbarProgress', {
        // 传 -1 表示清除，避免用 null 与「0%」混淆。
        'value': progress == null ? -1.0 : progress.clamp(0.0, 1.0),
      });
    } catch (_) {
      // 忽略：任务栏进度是锦上添花。
    }
  }

  @override
  Future<void> setCloseToTray(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setCloseToTray', {'enabled': enabled});
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '设置关闭到托盘失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  @override
  Future<void> setTrayVisible(bool visible) async {
    try {
      await _channel.invokeMethod<void>('setTrayVisible', {'visible': visible});
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '设置托盘图标失败',
        fields: {'kind': describeError(e)},
      );
    }
  }
}

/// 当前平台的窗口能力。
///
/// 只有 Windows 有实现（runner 侧 `window_features.cpp`）；其它平台返回
/// 空实现，调用方不需要判断 `Platform.isWindows`。
///
/// 用 `Platform.isWindows` 而不是 `defaultTargetPlatform`：后者在单元测试里
/// 默认是 android，而这里要的是「宿主进程是不是 Windows runner」。
final windowHostProvider = Provider<WindowHost>((ref) {
  if (Platform.isWindows) return const MethodChannelWindowHost();
  return const UnsupportedWindowHost();
});
