import 'package:flutter/material.dart';

/// Pomelo 设计令牌:全应用唯一的间距/圆角/图标徽章/字号数值来源。
///
/// 与 UI_DESIGN.md §2–§4 一一对应。新增 UI 只允许使用这里的值;
/// 需要新数值时先改这里,再改文档,不允许在页面里发明新令牌。
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;

  /// 页面水平边距(桌面端尽量铺满,左右只留 8)。
  static const double page = sm;

  /// 分割线左缩进 = page(8) + leading + horizontalTitleGap(10)，
  /// 保证分隔线起点与行内文字左边缘重合。
  static const double dividerIndentSettings = 46; // 8 + 28 徽章 + 10
  static const double dividerIndentTrack = 58; // 8 + 40 封面 + 10

  /// 底部浮层占用高度：迷你播放胶囊 + 底部导航胶囊 + 间距，
  /// 列表底部留出这么多，避免最后一行被浮层遮住。
  ///
  /// 这是**默认导航高度**下的值，仅用作旧代码与无 Provider 场景的兜底。
  /// 导航胶囊高度可在设置里调整，需要精确留白时请用 [floatingBottomInset]。
  static const double floatingPlayerInset = 150;

  /// 迷你播放胶囊（含顶部进度条与上下内边距）的估算高度。
  static const double miniPlayerHeight = 62;

  /// 导航胶囊与上方迷你播放胶囊之间的间距。
  static const double floatingStackGap = 8;

  /// 底部浮层的实际总高度：迷你播放胶囊 + 间距 + 导航胶囊。
  ///
  /// 导航胶囊高度由用户在设置里调整，写死常量会让「调高后列表底部被压住」。
  /// [navHeight] 传当前生效的胶囊高度（不含安全区）。
  static double floatingBottomInset(double navHeight) =>
      miniPlayerHeight + floatingStackGap + navHeight + md;

  /// 分组列表页整体 padding(底部预留底部浮层空间)。
  ///
  /// 同 [floatingPlayerInset]：默认高度下的兜底值。有 Provider 的页面
  /// 请用 `AppSpacing.pagePaddingFor(navHeight)` 得到跟随设置的值。
  static const EdgeInsets pagePadding = EdgeInsets.fromLTRB(
    page,
    sm,
    page,
    floatingPlayerInset,
  );

  /// 与 [pagePadding] 相同，但底部留白按当前导航胶囊高度计算。
  ///
  /// [extraBottom] 用于叠加系统安全区：浮层贴着屏幕底边，安全区在它下面。
  static EdgeInsets pagePaddingFor(
    double navHeight, {
    double extraBottom = 0,
  }) => EdgeInsets.fromLTRB(
    page,
    sm,
    page,
    floatingBottomInset(navHeight) + extraBottom,
  );

  /// 封面网格间距。
  static const double gridGap = md;

  /// 底部浮层(导航胶囊、迷你播放胶囊)的最大宽度。
  ///
  /// 两者必须用同一个值,否则在平板上会出现一条宽一条窄。
  static const double floatingMaxWidth = 760;

  /// 底部浮层与屏幕左右边缘的留白。
  static const double floatingSideInset = md;
}

/// 均衡器页面专用尺寸。
///
/// 单独放一组而不是塞进 [AppSpacing]：这些是某个具体控件的结构尺寸
/// （标签定宽等），不是通用间距，混在一起会让 AppSpacing 失去
/// "间距阶梯"的含义。
abstract final class AppEqualizer {
  /// 每行左侧频率标签的宽度（"31" 到 "16k" 都能放下）。
  static const double bandLabelWidth = 40;

  /// 每行右侧 dB 值的宽度（"+15.0" / "-15.0" 都能放下且不跳）。
  static const double gainLabelWidth = 48;

  /// 预设网格单个格子的高度。
  static const double presetTileHeight = 48;

  /// 超过这个正增益（dB）就提示可能削波。
  static const double clipWarnThreshold = 6;
}

abstract final class AppRadius {
  /// 图标块。
  static const double badge = 8;

  /// 分组卡 / 输入框 / 封面。
  static const double card = 12;

  /// 浮动卡(迷你播放条等)。
  static const double floating = 16;

  /// 玻璃底栏(全应用唯一玻璃效果)。
  static const double glass = 26;

  /// 弹层顶角。
  static const double sheet = 28;

  static final BorderRadius badgeBorder = BorderRadius.circular(badge);
  static final BorderRadius cardBorder = BorderRadius.circular(card);
  static final BorderRadius floatingBorder = BorderRadius.circular(floating);
}

/// 设置行等"语义图标"的徽章:底色/前景跟随主题色(全应用只有一个强调色)。
abstract final class AppIconBadge {
  static const double size = 28;
  static const double glyphSize = 16;

  static Color background(ColorScheme scheme) =>
      scheme.primary.withValues(alpha: 0.12);

  static Color foreground(ColorScheme scheme) => scheme.primary;
}

/// 字号令牌(字重在使用处声明:w600 用于行标题/选中态)。
abstract final class AppText {
  /// 分组标题。
  static const double sectionHeader = 12;

  /// 列表行主标题。
  static const double rowTitle = 14;

  /// 列表行副标题。
  static const double rowSubtitle = 12;

  /// 紧凑文字:时间、角标、底栏标签(下限 12,保证可读性)。
  static const double compact = 12;

  /// 网格卡标题。
  static const double cardTitle = 13;

  /// 弹层 / 空状态标题。
  static const double heading = 16;

  /// 详情页头部标题、品牌字。
  static const double detailTitle = 18;

  /// 播放页歌名等大标题。
  static const double displayTitle = 22;
}

/// 覆盖在图片/沉浸页上的一次性颜色(§2 例外表)。
abstract final class AppOverlay {
  /// 播放页背景压暗层。
  static const Color scrim = Color(0xB3000000);

  /// 播放页封面投影。
  static const Color coverShadow = Color(0x66000000);
}
