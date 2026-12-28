import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/platform/platform_capabilities.dart';

/// 播放页全屏的底层能力：桌面端切窗口全屏，移动端切沉浸式状态栏。
///
/// 抽象成接口是为了可单测：window_manager / SystemChrome 在单测里不可用，
/// 状态机与失败回滚用假实现覆盖。
abstract interface class PlayerFullscreenBackend {
  /// 是否桌面窗口平台（决定走窗口全屏还是沉浸式状态栏）。
  bool get isDesktop;

  /// 桌面端：窗口全屏开关。
  Future<void> setWindowFullScreen(bool value);

  /// 移动端：沉浸式（隐藏状态栏 / 导航栏）开关。
  Future<void> setImmersive(bool value);
}

/// 默认实现：桌面走 `window_manager`，移动端走 `SystemChrome`。
class SystemPlayerFullscreenBackend implements PlayerFullscreenBackend {
  const SystemPlayerFullscreenBackend();

  @override
  bool get isDesktop => PlatformCapabilities.current().hasDesktopWindow;

  @override
  Future<void> setWindowFullScreen(bool value) async {
    if (!isDesktop) return;
    await windowManager.setFullScreen(value);
  }

  @override
  Future<void> setImmersive(bool value) async {
    if (isDesktop) return;
    await SystemChrome.setEnabledSystemUIMode(
      value ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
    );
  }
}

/// 播放页是否处于全屏状态。
///
/// 只表达「播放页触发的全屏」：用户手动把窗口最大化/全屏不算在内，退出
/// 播放页时也只还原自己切进去的那一次。
class PlayerFullscreenController extends Notifier<bool> {
  @override
  bool build() => false;

  PlayerFullscreenBackend get _backend =>
      ref.read(playerFullscreenBackendProvider);

  /// 切换全屏。底层失败时回滚状态，不让按钮显示「已全屏」而窗口没变。
  Future<void> set(bool value) async {
    if (state == value) return;
    final backend = _backend;
    try {
      if (backend.isDesktop) {
        await backend.setWindowFullScreen(value);
      } else {
        await backend.setImmersive(value);
      }
      state = value;
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        value ? '进入全屏失败' : '退出全屏失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      state = !value;
    }
  }

  Future<void> toggle() => set(!state);

  /// 退出全屏（关闭播放页 / ESC 时调用）；本来就不在全屏则什么都不做。
  Future<void> exit() => set(false);
}

/// 后端实例；测试里 override 成假实现。
final playerFullscreenBackendProvider = Provider<PlayerFullscreenBackend>(
  (ref) => const SystemPlayerFullscreenBackend(),
);

final playerFullscreenProvider =
    NotifierProvider<PlayerFullscreenController, bool>(
      PlayerFullscreenController.new,
    );
