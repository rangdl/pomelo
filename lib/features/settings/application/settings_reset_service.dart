import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugins/domain/fallback_chain.dart';
import '../../playback/presentation/playback_providers.dart';
import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/app_font.dart';
import '../../../shared/settings/auto_check_update.dart';
import '../../../shared/settings/cache_limit.dart';
import '../../../shared/settings/desktop_lyric.dart';
import '../../../shared/settings/equalizer.dart';
import '../../../shared/settings/home_section_order.dart';
import '../../../shared/settings/lock_screen_lyric.dart';
import '../../../shared/settings/lyric_alignment.dart';
import '../../../shared/settings/lyric_color.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../../../shared/settings/lyric_display_intent.dart';
import '../../../shared/settings/loudness_normalization.dart';
import '../../../shared/settings/nav_animation.dart';
import '../../../shared/settings/nav_bar_style.dart';
import '../../../shared/settings/offline_library.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../../../shared/settings/reset_defaults.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/settings/theme_color.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/settings/tls_policy.dart';

/// 一键还原设置。
///
/// 两件事必须成对做，缺一个都会留下「看起来还原了、实际没还原」的坑：
/// 1. **清掉磁盘上的键**（白名单，见 [resettableSettingsKeys]）；
/// 2. **把内存里的 Notifier 恢复到默认值**——它们都在 `build()` 里读
///    `settingsStoreProvider`，只清磁盘不重置内存，界面仍显示旧值，
///    而且下一次 `set()` 会把旧值写回去。
///
/// 各 Notifier 的 `resetToDefault()` 内部**同时**做这两件事（改 state +
/// 删键），所以这里逐个调用即可；顺序无关紧要，因为每个 Notifier 只管
/// 自己那几个键。
class SettingsResetService {
  SettingsResetService(this._ref);

  final Ref _ref;

  /// 执行还原，返回实际被清掉的键（用于日志与 UI 提示）。
  ///
  /// 不碰 [protectedSettingsKeys] 里的任何一项：WebDAV 账号、备份配置、
  /// 选定的搜索插件都不参与还原。
  Future<List<String>> resetToDefaults() async {
    final store = _ref.read(settingsStoreProvider);
    // 先把「当前实际存在、且允许还原」的键记下来，用于返回与日志。
    final before = settingsKeysToReset(store.keys);

    _ref.read(themeModeOptionProvider.notifier).resetToDefault();
    _ref.read(audioQualityProvider.notifier).resetToDefault();
    _ref.read(themeColorProvider.notifier).resetToDefault();
    _ref.read(cacheLimitProvider.notifier).resetToDefault();
    _ref.read(navAnimationProvider.notifier).resetToDefault();
    _ref.read(tlsPolicyProvider.notifier).resetToDefault();
    _ref.read(equalizerConfigProvider.notifier).resetToDefault();
    _ref.read(openPlayerOnPlayProvider.notifier).resetToDefault();
    _ref.read(autoCheckUpdateProvider.notifier).resetToDefault();
    _ref.read(lockScreenLyricModeProvider.notifier).resetToDefault();
    await _ref.read(desktopLyricSettingsProvider.notifier).resetToDefault();
    _ref.read(lyricAlignmentProvider.notifier).resetToDefault();
    _ref.read(lyricColorModeProvider.notifier).resetToDefault();
    _ref.read(lyricOffsetProvider.notifier).resetToDefault();
    _ref.read(loudnessNormalizationProvider.notifier).resetToDefault();
    _ref.read(lyricDisplayIntentProvider.notifier).resetToDefault();
    _ref.read(homeSectionOrderProvider.notifier).resetToDefault();
    _ref.read(navBarMetricsProvider.notifier).resetToDefault();
    _ref.read(circuitBreakerConfigProvider.notifier).resetToDefault();
    _ref.read(consecutiveFailureLimitProvider.notifier).resetToDefault();
    await _ref.read(fallbackChainsProvider.notifier).resetToDefault();
    await _ref.read(offlineLibraryEnabledProvider.notifier).resetToDefault();
    await _ref.read(localLibraryPathProvider.notifier).resetToDefault();

    // 字体：切回系统默认并删除字体键（含自定义字体的路径）。
    await _ref.read(appFontProvider.notifier).resetToDefault();

    await _resetPlayerVolumeAndSpeed();

    AppLogger.instance.info(
      LogModule.storage,
      '设置已还原为默认值',
      fields: {'keys': '${before.length}'},
    );
    return before;
  }

  /// 音量与速度不是「设置项」而是播放器实例属性，单独重置。
  ///
  /// 除了改播放器内存值，还要删掉持久化键：这两个键在白名单里，只改内存
  /// 的话下次启动会把旧值读回来，等于没还原。
  Future<void> _resetPlayerVolumeAndSpeed() async {
    await _ref.read(settingsStoreProvider).removeKeys(['volume', 'speed']);
    try {
      final player = _ref.read(audioPlayerProvider);
      await player.setVolume(100);
      await player.setSpeed(1.0);
    } catch (_) {
      // 单测或未注入播放器时跳过：设置本身已经还原，声音下次启动即默认。
    }
  }
}

final settingsResetServiceProvider = Provider<SettingsResetService>(
  SettingsResetService.new,
);
