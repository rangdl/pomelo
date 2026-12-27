import 'dart:io' show Platform;

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 平台能力分支的唯一出口（规范 §9：页面层不得直接出现 `Platform.is*`）。
///
/// 这里只回答「当前系统具备哪项能力」，不做任何视觉/布局分支；视觉与布局
/// 一律走 `DeviceTier` / `WidthBand`。测试可直接覆写 [platformCapabilitiesProvider]。
class PlatformCapabilities {
  const PlatformCapabilities({
    required this.isWindows,
    required this.isMacOS,
    required this.isLinux,
    required this.isIOS,
    required this.isAndroid,
  });

  factory PlatformCapabilities.current() => PlatformCapabilities(
    isWindows: Platform.isWindows,
    isMacOS: Platform.isMacOS,
    isLinux: Platform.isLinux,
    isIOS: Platform.isIOS,
    isAndroid: Platform.isAndroid,
  );

  final bool isWindows;
  final bool isMacOS;
  final bool isLinux;
  final bool isIOS;
  final bool isAndroid;

  /// 是否有系统级桌面窗口能力（窗口管理、另存为对话框等）。
  bool get hasDesktopWindow => isWindows || isMacOS || isLinux;

  /// 是否有系统目录选择器（file_selector 的 getDirectoryPath）。
  bool get hasDirectoryPicker => !isIOS;

  /// 是否有桌面歌词独立窗口能力（仅 Windows runner 实现）。
  bool get hasDesktopLyricWindow => isWindows;
}

/// 当前运行环境的平台能力；测试可用 `overrideWithValue` 替换。
final platformCapabilitiesProvider = Provider<PlatformCapabilities>(
  (ref) => PlatformCapabilities.current(),
);
