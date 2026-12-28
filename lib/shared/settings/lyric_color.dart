import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 播放页歌词的配色方案。
///
/// 默认 [followTheme]：跟着「主题色」设置走，换主题色歌词颜色一起换。
/// 其余几项是固定色板（与桌面歌词的 `DesktopLyricColor` 同一套色值，去掉
/// 黑色——播放页底色是封面压暗后的深色，黑字看不清），用于主题色在某些
/// 封面上对比度不够时手动指定。
enum LyricColorMode {
  followTheme(null, '跟随主题'),
  white(Color(0xFFFFFFFF), '白色'),
  yellow(Color(0xFFFFD54F), '黄色'),
  pink(Color(0xFFFF80AB), '粉色'),
  cyan(Color(0xFF80DEEA), '青色'),
  green(Color(0xFF81C784), '绿色');

  const LyricColorMode(this.color, this.label);

  /// 固定色；null 表示跟随主题色（运行时从 `colorScheme.primary` 取）。
  final Color? color;

  /// 设置页展示名。
  final String label;

  /// 默认跟随主题：升级后行为与「歌词跟随主题色」一致，不需要用户重新选。
  static const LyricColorMode defaults = LyricColorMode.followTheme;

  static LyricColorMode fromName(String? name) => LyricColorMode.values
      .firstWhere((m) => m.name == name, orElse: () => defaults);
}

/// 歌词各层级的实际颜色：由 [LyricColorMode] 与当前主题算出。
///
/// 所有层级共用同一个基准色，只改不透明度——比例沿用原来的白色 overlay
/// 令牌（`AppOverlay.onMediaHigh/Medium/Low/Disabled`）。换成固定色板时
/// 层次关系与白色完全一致，不会出现「某一层反而比另一层亮」。
@immutable
class LyricPalette {
  const LyricPalette(this.base);

  /// 按设置与当前主题色解析。
  ///
  /// [LyricColorMode.followTheme] 取 `colorScheme.primary`（即设置里选中的
  /// 主题色原色，见 `app/theme.dart`）；其余取枚举里的固定色。
  factory LyricPalette.resolve(LyricColorMode mode, ColorScheme scheme) =>
      LyricPalette(mode.color ?? scheme.primary);

  /// 基准色（不透明）。
  final Color base;

  /// 当前行正文 / 逐字已唱部分。
  Color get active => base;

  /// 当前行译文。
  Color get translation => base.withValues(alpha: _mediumAlpha);

  /// 非当前行正文、当前行逐字未唱部分、当前行音译。
  Color get idle => base.withValues(alpha: _lowAlpha);

  /// 非当前行的译文 / 音译。
  Color get muted => base.withValues(alpha: _disabledAlpha);

  // 比例沿用原白色 overlay 令牌：0xB3(onMediaMedium) / 0x8A(onMediaLow) /
  // 0x3D(onMediaDisabled)。
  static const double _mediumAlpha = 0xB3 / 0xFF;
  static const double _lowAlpha = 0x8A / 0xFF;
  static const double _disabledAlpha = 0x3D / 0xFF;
}

final lyricColorModeProvider =
    NotifierProvider<LyricColorModeNotifier, LyricColorMode>(
      LyricColorModeNotifier.new,
    );

class LyricColorModeNotifier extends Notifier<LyricColorMode> {
  static const String _key = 'lyricColor';

  @override
  LyricColorMode build() => LyricColorMode.fromName(
    ref.watch(settingsStoreProvider).read<String>(_key),
  );

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = LyricColorMode.defaults;
    await ref.read(settingsStoreProvider).removeKeys([_key]);
  }

  Future<void> set(LyricColorMode mode) async {
    if (mode == state) return;
    state = mode;
    await ref.read(settingsStoreProvider).patch({_key: mode.name});
  }
}
