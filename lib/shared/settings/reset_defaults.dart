/// 设置一键还原：只清**界面偏好类**的键。
///
/// **绝不 `clear()` 整份 settings.json**。同一个文件里除了主题/音量，还塞着
/// 登录凭证、音源配置这些用户很难重建的东西——一键还原把它们一起清掉，
/// 用户只能重新登录、重新配置每个插件。
///
/// 所以这里用**白名单**：只有明确列出的键会被删。新增设置项时如果希望它
/// 参与还原，加到 [resettableSettingsKeys]；不希望就什么都不用做——
/// 漏加只会「还原后这一项保持原样」，不会误删用户数据。
///
/// 纯常量，不依赖 Flutter，便于单测。
library;

/// 参与「一键还原」的设置键。
///
/// 按主题分组，顺序与设置页大致对应，便于维护时对照。
const List<String> resettableSettingsKeys = [
  // ---- 外观 ----
  'themeMode',
  'themeColor',
  'fontKind',
  'customFontPath',
  'customFontName',
  'navAnimation',
  // 导航胶囊的尺寸（7 个字段，见 NavBarMetrics._keys）
  'navHeight',
  'navItemWidth',
  'navInset',
  'navIconSize',
  'navFontSize',
  'navIconTextGap',
  'navIconTopPadding',
  'homeSectionOrder',

  // 桌面歌词窗口（Windows）
  'desktopLyricEnabled',
  'desktopLyricLocked',
  'desktopLyricClickThrough',
  'desktopLyricFontSize',
  'desktopLyricTextColor',
  'desktopLyricStrokeColor',
  'desktopLyricX',
  'desktopLyricY',

  // ---- 播放 ----
  'audioQuality',
  'equalizer',
  'speed',
  'volume',
  'openPlayerOnPlay',
  'autoCheckUpdate',
  'lockScreenLyricMode',
  'lyricAlignment',
  'lyricColor',
  'lyricOffsetMs',
  'loudnessNormalization',
  'lyricDisplayIntent',

  // ---- 可靠性 ----
  'breakerThreshold',
  'breakerCooldownMinutes',
  'consecutiveFailureLimit',
  'fallbackChains',

  // ---- 缓存 ----
  'cacheLimitMb',
  'tlsPolicy',
  'offlineLibraryEnabled',
  'localLibraryPath',
];

/// **不参与还原**的键及其原因（供 UI 提示与审查对照）。
///
/// 这些是「用户配置了一次就要长期保留」的内容，清掉代价远大于收益。
/// 放在同一个文件里是为了让维护者一眼看到边界——新增白名单项时如果与这里
/// 冲突，应该先想清楚。
const Map<String, String> protectedSettingsKeys = {
  'baseUrl': 'WebDAV 备份地址，清掉要重新输入',
  'username': 'WebDAV 账号',
  'includeCredentials': '备份是否含凭证，属于安全偏好',
  'scope': '备份范围选择',
  'selectedSearchPluginId': '用户选定的搜索插件，属于使用习惯',
  'searchHistory': '搜索历史，不是「设置」',
};

/// 从现有设置里挑出需要删除的键。
///
/// 只返回「确实存在」的键：不存在的不必写盘，也让返回结果能直接用于日志
/// （「这次清掉了哪几项」）。
///
/// [knownKeys] 用来过滤未知键：`settings.json` 里可能有旧版本遗留、当前
/// 代码已不再读取的键，还原时顺手清掉它们是无害的，但**必须先确认它们
/// 不在保护名单里**——保护名单优先级高于白名单。
List<String> settingsKeysToReset(Iterable<String> existingKeys) {
  final protected = protectedSettingsKeys.keys.toSet();
  final resettable = resettableSettingsKeys.toSet();
  final out = <String>[];
  for (final key in existingKeys) {
    if (!resettable.contains(key)) continue;
    if (protected.contains(key)) continue;
    out.add(key);
  }
  out.sort();
  return out;
}
