import 'package:flutter/material.dart';

import '../shared/ui/tokens.dart';

/// 构建指定亮度和主题色的应用主题。
///
/// 主题色由设置页的 [AppThemeColor] 提供(seed),全应用唯一强调色来源。
/// [fontFamily] 为设置页选中的字体 family(内置/自定义);为空时用系统默认。
/// 背景走 iOS 分组列表风格(浅灰底 + 卡片 / 深灰底 + 深卡片),
/// 组件样式集中在这里统一,页面不写样式覆盖。
ThemeData pomeloTheme(
  Brightness brightness,
  Color seedColor, {
  String? fontFamily,
}) {
  final base = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: brightness,
  );
  final isDark = brightness == Brightness.dark;
  final scaffoldBg = isDark ? const Color(0xFF1C1C1E) : const Color(0xFFF2F2F7);
  // 列表/卡片底色:浅色下纯白,与灰底形成清爽分层(参照 iOS 设置分组)。
  final cardColor = isDark ? const Color(0xFF2C2C2E) : Colors.white;
  // 中性色 surface 家族:seed 派生会带上橙色调,这里统一压成中性灰/白,
  // 让全应用背景、卡片、输入框、浮动条都走同一套干净底色(只在一处定义)。
  final neutralSurface = isDark ? const Color(0xFF2C2C2E) : Colors.white;
  final neutralSurfaceLow = isDark
      ? const Color(0xFF232325)
      : const Color(0xFFF7F7FA);
  final neutralSurfaceHigh = isDark
      ? const Color(0xFF333336)
      : const Color(0xFFEFEFF4);
  final scheme = base.copyWith(
    // 主题色直接用设置里选中的原色,不再让 M3 把 seed 压到 tone 40:
    // 否则「选色时看到的」与「实际用的」不是一个颜色,整体偏暗一档。
    primary: seedColor,
    // 原色是中等亮度,M3 派生的 onPrimary(深色模式下是暗色)在它上面读不清,
    // 按亮度在黑白之间取对比度更高的那个。
    onPrimary:
        ThemeData.estimateBrightnessForColor(seedColor) == Brightness.dark
        ? Colors.white
        : Colors.black,
    surface: neutralSurface,
    surfaceContainerLowest: isDark ? const Color(0xFF141416) : Colors.white,
    surfaceContainerLow: neutralSurfaceLow,
    surfaceContainer: isDark
        ? const Color(0xFF282829)
        : const Color(0xFFF7F7FA),
    surfaceContainerHigh: neutralSurfaceHigh,
    surfaceContainerHighest: isDark
        ? const Color(0xFF3A3A3D)
        : const Color(0xFFE8E8EE),
    onSurface: isDark ? const Color(0xFFEDEDED) : const Color(0xFF1C1C1E),
    onSurfaceVariant: isDark
        ? const Color(0xFFA8A8AD)
        : const Color(0xFF6B6B70),
  );
  final buttonShape = RoundedRectangleBorder(
    borderRadius: AppRadius.cardBorder,
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    fontFamily: fontFamily,
    scaffoldBackgroundColor: scaffoldBg,

    // 交互反馈：悬停/按压覆盖层统一走 AppInteraction 令牌，桌面端才出现
    // 悬停态；`ListTile` / `InkWell` 未显式传色时都会回落到这里。
    hoverColor: AppInteraction.hoverOverlay(scheme),
    highlightColor: AppInteraction.pressedOverlay(scheme),
    splashColor: AppInteraction.pressedOverlay(scheme),

    // 桌面滚动条：按 DeviceTier 在 PomeloScrollBehavior 里挂载，这里只定样式。
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.dragged)
            ? AppScrollbar.thicknessHover
            : AppScrollbar.thickness,
      ),
      radius: const Radius.circular(AppRadius.badge),
      thumbColor: WidgetStateProperty.resolveWith(
        (states) =>
            states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.dragged)
            ? AppScrollbar.thumbHover(scheme)
            : AppScrollbar.thumb(scheme),
      ),
      trackVisibility: const WidgetStatePropertyAll(false),
      interactive: true,
    ),

    // 顶栏:与页面背景融为一体,标题字号收敛(参照图二「设置」的小标题)。
    appBarTheme: AppBarTheme(
      centerTitle: true,
      elevation: 0,
      scrolledUnderElevation: 0,
      backgroundColor: scaffoldBg,
      surfaceTintColor: Colors.transparent,
      toolbarHeight: 44,
      titleTextStyle: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: scheme.onSurface,
        fontFamily: fontFamily,
      ),
    ),

    // 卡片:无阴影,圆角 12,白底(深色为深卡片),分层只靠色块差。
    cardTheme: CardThemeData(
      elevation: 0,
      color: cardColor,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBorder),
    ),

    // 分割线：0.5 逻辑像素（细分隔线），列表看起来更轻。
    dividerTheme: DividerThemeData(
      space: 1,
      thickness: 0.5,
      color: scheme.outlineVariant,
    ),

    // 桌面侧栏:与内容区有轻微分层(iPad 设置风格)。
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: scheme.surfaceContainerLow,
    ),

    // 列表行:紧凑化(iOS 分组列表的精致密度),全局一处定义。
    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(
        horizontal: AppSpacing.page,
        vertical: 0,
      ),
      minVerticalPadding: 10,
      dense: true,
      horizontalTitleGap: 10,
      minLeadingWidth: AppIconBadge.size,
      mouseCursor: WidgetStatePropertyAll(AppInteraction.clickCursor),
    ),

    // 输入框:iOS 搜索框风格,填充色圆角无边框。
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerHigh,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 10,
      ),
      border: OutlineInputBorder(
        borderRadius: AppRadius.cardBorder,
        borderSide: BorderSide.none,
      ),
    ),

    // 标签页:主题色下划线指示,未选中次要色。
    tabBarTheme: TabBarThemeData(
      labelColor: scheme.primary,
      unselectedLabelColor: scheme.onSurfaceVariant,
      labelStyle: TextStyle(
        fontSize: AppText.rowTitle,
        fontWeight: FontWeight.w600,
        fontFamily: fontFamily,
      ),
      unselectedLabelStyle: TextStyle(
        fontSize: AppText.rowTitle,
        fontFamily: fontFamily,
      ),
      indicatorSize: TabBarIndicatorSize.tab,
      indicator: UnderlineTabIndicator(
        borderSide: BorderSide(width: 2, color: scheme.primary),
      ),
      dividerColor: Colors.transparent,
    ),

    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBorder),
    ),

    // 标签/开关胶囊:Chip 不再用 M3 默认全圆角与描边。
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: AppRadius.badgeBorder),
      side: BorderSide.none,
      backgroundColor: scheme.surfaceContainerHigh,
      selectedColor: scheme.primary.withValues(alpha: 0.14),
      showCheckmark: false,
      labelStyle: TextStyle(
        fontSize: AppText.rowSubtitle,
        color: scheme.onSurface,
        fontFamily: fontFamily,
      ),
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
    ),

    // 滑杆:全应用统一轨道/滑块,播放页只覆盖颜色。
    sliderTheme: SliderThemeData(
      trackHeight: 3,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      activeTrackColor: scheme.primary,
      inactiveTrackColor: scheme.primary.withValues(alpha: 0.2),
      thumbColor: scheme.primary,
      overlayColor: scheme.primary.withValues(alpha: 0.12),
    ),

    // 开关:选中态固定系统绿,不跟主题色。开关是「开/关」状态语义,
    // 颜色恒定才好认(绿 = 开);未选中态仍走中性色。
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? AppSwitch.thumb
            : scheme.outline,
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? AppSwitch.on
            : scheme.surfaceContainerHighest,
      ),
    ),

    // 下拉菜单:圆角 12、无重投影,与卡片语言一致。
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surfaceContainerHigh,
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBorder),
      textStyle: TextStyle(
        fontSize: AppText.rowTitle,
        color: scheme.onSurface,
        fontFamily: fontFamily,
      ),
    ),

    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.cardBorder),
    ),

    // 页面转场:桌面用轻量淡入,移动端保持系统缩放过渡。
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.android: ZoomPageTransitionsBuilder(),
        TargetPlatform.macOS: ZoomPageTransitionsBuilder(),
        TargetPlatform.iOS: ZoomPageTransitionsBuilder(),
      },
    ),

    bottomSheetTheme: const BottomSheetThemeData(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(AppRadius.sheet),
        ),
      ),
    ),

    // 按钮统一圆角 12(替代 M3 默认全圆角,贴合整体卡片语言)。
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(shape: buttonShape),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(shape: buttonShape),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(shape: buttonShape),
    ),
  );
}
