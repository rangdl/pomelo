import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 桌面歌词窗口的字号档位。
///
/// 用固定档位轮换而不是滑杆：设置页的 `CycleSettingItem` 点一下就换一档，
/// 不必为这一个选项专门做弹层；四档覆盖「不挡桌面」到「离远了也能看清」。
enum DesktopLyricFontSize {
  small(24, '小'),
  medium(30, '中（默认）'),
  large(36, '大'),
  huge(44, '特大');

  const DesktopLyricFontSize(this.size, this.label);

  /// 逻辑像素字号；原生窗口按显示器 DPI 缩放。
  final double size;

  final String label;

  static DesktopLyricFontSize fromName(String? name) =>
      DesktopLyricFontSize.values.firstWhere(
        (v) => v.name == name,
        orElse: () => DesktopLyricFontSize.medium,
      );
}

/// 桌面歌词可选颜色（文字颜色与描边颜色共用一套色板）。
enum DesktopLyricColor {
  white(Color(0xFFFFFFFF), '白色'),
  black(Color(0xFF111111), '黑色'),
  yellow(Color(0xFFFFD54F), '黄色'),
  pink(Color(0xFFFF80AB), '粉色'),
  cyan(Color(0xFF80DEEA), '青色'),
  green(Color(0xFF81C784), '绿色');

  const DesktopLyricColor(this.color, this.label);

  final Color color;
  final String label;

  static DesktopLyricColor fromName(String? name) => DesktopLyricColor.values
      .firstWhere((v) => v.name == name, orElse: () => DesktopLyricColor.white);
}

/// 桌面歌词窗口的持久化设置。
///
/// 位置 [positionX] / [positionY] 是**原生窗口坐标（屏幕物理像素）**：
/// 原生侧直接用它给窗口落位，并在下次显示时钳制到最近的显示器工作区。
@immutable
class DesktopLyricSettings {
  const DesktopLyricSettings({
    this.enabled = false,
    this.locked = false,
    this.clickThrough = false,
    this.fontSize = DesktopLyricFontSize.medium,
    this.textColor = DesktopLyricColor.white,
    this.strokeColor = DesktopLyricColor.black,
    this.positionX,
    this.positionY,
  });

  final bool enabled;

  /// 锁定位置：开启后鼠标拖动不生效（仍然显示与更新歌词）。
  final bool locked;

  /// 鼠标穿透：开启后点击直接落到下面的窗口（歌词窗口不接收鼠标）。
  final bool clickThrough;

  final DesktopLyricFontSize fontSize;
  final DesktopLyricColor textColor;

  /// 描边颜色；描边始终绘制，保证浅色桌面背景上也看得清。
  final DesktopLyricColor strokeColor;

  /// 上次拖动后的窗口左上角（屏幕物理像素）；null 表示还没保存过。
  final double? positionX;
  final double? positionY;

  bool get hasSavedPosition => positionX != null && positionY != null;

  DesktopLyricSettings copyWith({
    bool? enabled,
    bool? locked,
    bool? clickThrough,
    DesktopLyricFontSize? fontSize,
    DesktopLyricColor? textColor,
    DesktopLyricColor? strokeColor,
    double? positionX,
    double? positionY,
  }) {
    return DesktopLyricSettings(
      enabled: enabled ?? this.enabled,
      locked: locked ?? this.locked,
      clickThrough: clickThrough ?? this.clickThrough,
      fontSize: fontSize ?? this.fontSize,
      textColor: textColor ?? this.textColor,
      strokeColor: strokeColor ?? this.strokeColor,
      positionX: positionX ?? this.positionX,
      positionY: positionY ?? this.positionY,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DesktopLyricSettings &&
          enabled == other.enabled &&
          locked == other.locked &&
          clickThrough == other.clickThrough &&
          fontSize == other.fontSize &&
          textColor == other.textColor &&
          strokeColor == other.strokeColor &&
          positionX == other.positionX &&
          positionY == other.positionY;

  @override
  int get hashCode => Object.hash(
    enabled,
    locked,
    clickThrough,
    fontSize,
    textColor,
    strokeColor,
    positionX,
    positionY,
  );
}

const String kDesktopLyricEnabledKey = 'desktopLyricEnabled';
const String kDesktopLyricLockedKey = 'desktopLyricLocked';
const String kDesktopLyricClickThroughKey = 'desktopLyricClickThrough';
const String kDesktopLyricFontSizeKey = 'desktopLyricFontSize';
const String kDesktopLyricTextColorKey = 'desktopLyricTextColor';
const String kDesktopLyricStrokeColorKey = 'desktopLyricStrokeColor';
const String kDesktopLyricXKey = 'desktopLyricX';
const String kDesktopLyricYKey = 'desktopLyricY';

const List<String> desktopLyricSettingsKeys = [
  kDesktopLyricEnabledKey,
  kDesktopLyricLockedKey,
  kDesktopLyricClickThroughKey,
  kDesktopLyricFontSizeKey,
  kDesktopLyricTextColorKey,
  kDesktopLyricStrokeColorKey,
  kDesktopLyricXKey,
  kDesktopLyricYKey,
];

final desktopLyricSettingsProvider =
    NotifierProvider<DesktopLyricSettingsNotifier, DesktopLyricSettings>(
      DesktopLyricSettingsNotifier.new,
    );

class DesktopLyricSettingsNotifier extends Notifier<DesktopLyricSettings> {
  @override
  DesktopLyricSettings build() {
    final store = ref.watch(settingsStoreProvider);
    final px = store.read<num>(kDesktopLyricXKey)?.toDouble();
    final py = store.read<num>(kDesktopLyricYKey)?.toDouble();
    return DesktopLyricSettings(
      enabled: store.read<bool>(kDesktopLyricEnabledKey) ?? false,
      locked: store.read<bool>(kDesktopLyricLockedKey) ?? false,
      clickThrough: store.read<bool>(kDesktopLyricClickThroughKey) ?? false,
      fontSize: DesktopLyricFontSize.fromName(
        store.read<String>(kDesktopLyricFontSizeKey),
      ),
      textColor: DesktopLyricColor.fromName(
        store.read<String>(kDesktopLyricTextColorKey),
      ),
      strokeColor: _strokeColorFromStore(store),
      positionX: px,
      positionY: py,
    );
  }

  /// 描边颜色默认黑色；与文字颜色独立读取，避免 `firstWhere` 默认值串用。
  DesktopLyricColor _strokeColorFromStore(SettingsStore store) {
    final raw = store.read<String>(kDesktopLyricStrokeColorKey);
    return DesktopLyricColor.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => DesktopLyricColor.black,
    );
  }

  Future<void> setEnabled(bool value) async {
    if (value == state.enabled) return;
    state = state.copyWith(enabled: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricEnabledKey: value,
    });
  }

  Future<void> setLocked(bool value) async {
    if (value == state.locked) return;
    state = state.copyWith(locked: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricLockedKey: value,
    });
  }

  Future<void> setClickThrough(bool value) async {
    if (value == state.clickThrough) return;
    state = state.copyWith(clickThrough: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricClickThroughKey: value,
    });
  }

  Future<void> setFontSize(DesktopLyricFontSize value) async {
    if (value == state.fontSize) return;
    state = state.copyWith(fontSize: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricFontSizeKey: value.name,
    });
  }

  Future<void> setTextColor(DesktopLyricColor value) async {
    if (value == state.textColor) return;
    state = state.copyWith(textColor: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricTextColorKey: value.name,
    });
  }

  Future<void> setStrokeColor(DesktopLyricColor value) async {
    if (value == state.strokeColor) return;
    state = state.copyWith(strokeColor: value);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricStrokeColorKey: value.name,
    });
  }

  /// 拖动结束后记录窗口位置（屏幕物理像素）。
  Future<void> savePosition(double x, double y) async {
    final nx = (x * 10).round() / 10;
    final ny = (y * 10).round() / 10;
    if (nx == state.positionX && ny == state.positionY) return;
    state = state.copyWith(positionX: nx, positionY: ny);
    await ref.read(settingsStoreProvider).patch({
      kDesktopLyricXKey: nx,
      kDesktopLyricYKey: ny,
    });
  }

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = const DesktopLyricSettings();
    await ref.read(settingsStoreProvider).removeKeys(desktopLyricSettingsKeys);
  }
}
