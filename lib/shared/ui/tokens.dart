import 'package:flutter/material.dart';

/// Pomelo 设计令牌:全应用唯一的间距/圆角/图标徽章/字号数值来源。
///
/// 与 UI_DESIGN.md §2–§4 一一对应。新增 UI 只允许使用这里的值;
/// 需要新数值时先改这里,再改文档,不允许在页面里发明新令牌。
/// 动效时长与曲线不在这里,统一见 `shared/ui/motion.dart` 的 `AppMotion`。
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

  /// 导航胶囊与上方迷你播放胶囊之间的间距。
  ///
  /// 底部留白由 `shared/ui/page_bottom_inset.dart` 的实测高度计算，
  /// 不再用常量估算迷你播放胶囊高度（原先的 `miniPlayerHeight = 62` 已删除）。
  static const double floatingStackGap = 8;

  /// 页面底部留白统一走 `shared/ui/page_bottom_inset.dart` 的
  /// `pageBottomPadding`：它按「是否有播放胶囊 / 导航胶囊 / 安全区」计算，
  /// 不要再在这里加写死常量的 pagePadding。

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

  /// 沉浸页 / 图片上的主文字。
  static const Color onMediaHigh = Color(0xFFFFFFFF);

  /// 沉浸页 / 图片上的次级文字。
  static const Color onMediaMedium = Color(0xB3FFFFFF);

  /// 沉浸页 / 图片上的弱化文字。
  static const Color onMediaLow = Color(0x8AFFFFFF);

  /// 沉浸页 / 图片上的禁用文字。
  static const Color onMediaDisabled = Color(0x3DFFFFFF);
}

/// 开关(`Switch`)配色:选中态固定系统绿,不跟随主题色。
///
/// 开关承载的是「开 / 关」状态,颜色恒定才不会被误读成别的强调色;
/// 未选中态仍走主题的中性色(见 `app/theme.dart` 的 `switchTheme`)。
abstract final class AppSwitch {
  /// 选中态轨道色:iOS 系统绿。
  static const Color on = Color(0xFF34C759);

  /// 选中态滑块色。
  static const Color thumb = Color(0xFFFFFFFF);
}

/// release 下不依赖 Theme 的错误占位配色（§7.5 登记例外）。
///
/// `error_placeholder.dart` 在 `MaterialApp` 之上也可能运行，因此直接使用
/// 这里的常量，而不是依赖主题或 MediaQuery。
abstract final class AppErrorPlaceholder {
  static const Color background = Color(0xFF2A1F1F);
  static const Color icon = Color(0xFFE8A0A0);
  static const Color title = Color(0xFFF0E0E0);
  static const Color message = Color(0xFFB89A9A);
  static const Color detail = Color(0xFF8C7A7A);
}

/// 瞬态浮层的统一阴影(弹出菜单、音量/倍速浮层、拖拽代理等)。
///
/// 静态卡片/列表一律 `elevation: 0`，靠底色分层；只有浮在内容之上的
/// 瞬态浮层才允许使用此令牌（规范 §7.6）。
abstract final class AppElevation {
  /// 瞬态浮层的投影。
  static const List<BoxShadow> floating = [
    BoxShadow(color: Color(0x33000000), blurRadius: 24, offset: Offset(0, 8)),
  ];
}

/// 桌面端悬停/按压反馈令牌（规范 §5.1 / §7）。
///
/// 只在 `DeviceTier.desktop` 生效；移动端/平板触摸时不会出现悬停态。
/// 颜色统一从 `onSurface` 取透明度，浅色/深色主题自动适配。
abstract final class AppInteraction {
  /// 列表行 / 卡片 / 按钮悬停时的覆盖层透明度。
  static const double hoverOverlayAlpha = 0.06;

  /// 按压时的覆盖层透明度。
  static const double pressedOverlayAlpha = 0.12;

  /// 悬停覆盖层颜色。
  static Color hoverOverlay(ColorScheme scheme) =>
      scheme.onSurface.withValues(alpha: hoverOverlayAlpha);

  /// 按压覆盖层颜色。
  static Color pressedOverlay(ColorScheme scheme) =>
      scheme.onSurface.withValues(alpha: pressedOverlayAlpha);

  /// 桌面端可点击元素的鼠标指针（规范 §5.1）。
  ///
  /// Flutter 默认的 `adaptiveClickable` 在桌面端是箭头指针，不是手型；
  /// 这里统一用 `SystemMouseCursors.click`。
  static const MouseCursor clickCursor = SystemMouseCursors.click;
}

/// 桌面端滚动条令牌（规范 §5.1）。
abstract final class AppScrollbar {
  /// 常态轨道宽度。
  static const double thickness = 6;

  /// 悬停/拖动时轨道宽度。
  static const double thicknessHover = 8;

  /// 最小滑块长度。
  static const double minThumbLength = 32;

  /// 滚动条与内容边缘的间距。
  static const double margin = 2;

  /// 滑块颜色。
  static Color thumb(ColorScheme scheme) =>
      scheme.onSurfaceVariant.withValues(alpha: 0.55);

  /// 悬停/拖动时的滑块颜色。
  static Color thumbHover(ColorScheme scheme) =>
      scheme.onSurfaceVariant.withValues(alpha: 0.85);
}

/// 结构尺寸令牌(规范 §7.10)。
///
/// 页面禁止再写 76/208/400/460/320 等结构数字；确需新值先加这里并登记文档。
abstract final class AppLayout {
  /// 展开态左侧栏宽度。
  static const double sideNavExpanded = 208;

  /// 折叠态左侧栏宽度。
  static const double sideNavCollapsed = 76;

  /// 桌面端居中对话框内容宽度。
  static const double modalWidthDesktop = 480;

  /// 桌面端右侧面板宽度。
  static const double panelWidthDesktop = 420;

  /// 播放页封面最大边长。
  static const double playerCoverMax = 320;

  /// 状态行高度。
  static const double statusLineHeight = 16;

  /// 宽屏内容最大宽度。
  static const double contentMaxWidth = 960;

  /// 平板内容最大宽度。
  static const double contentMaxWidthTablet = 720;

  /// 移动端列表型弹层（评论、导入结果、队列等）占可用高度的上限比例。
  ///
  /// 按**上限语义**使用（`maxHeightFactor`）：内容短时按内容高度收缩，超出
  /// 该比例才封顶并在内部滚动；桌面面板铺满高度。
  static const double mobileListSheetHeightFactor = 0.72;

  /// 移动端弹层的最大高度比例（上限语义：内容短时按内容高度收缩）。
  ///
  /// 用于选项列表、设备选择等长度不定的弹层，避免撑满整屏。
  static const double mobileSheetMaxHeightFactor = 0.8;

  /// 数值步进器左右按钮的最小热区（移动端规范 ≥ 44）。
  static const double stepperButtonSize = 44;

  /// 数值步进器中间数值的最小宽度（等宽数字，避免位数变化时跳动）。
  static const double stepperValueMinWidth = 64;

  /// 搜索框右侧操作区宽度：固定预留两个图标的位置，加载/清空时不左右跳动。
  static const double searchSuffixWidth = 96;
}

/// 桌面歌词独立窗口（Windows）的尺寸与呈现令牌。
///
/// 数值是**逻辑像素**：原生侧按窗口所在显示器的 DPI 换算成物理像素。
abstract final class AppDesktopLyricWindow {
  /// 默认窗口宽。
  static const double width = 960;

  /// 默认窗口高（一行大字号歌词 + 边距，折行两行也放得下）。
  static const double height = 150;

  /// 窗口尺寸与默认边距是**逻辑像素**，原生侧按窗口所在显示器的 DPI 换算。

  /// 歌词行高倍率。
  static const double lineHeight = 1.22;

  /// 未唱字相对已唱字的透明度（扫光后半段）。
  static const double unsungAlpha = 0.55;

  /// 载荷缺失时的兜底字号。
  static const double defaultFontSize = 30;

  /// 不透明深色底板：不依赖平台透明窗口支持，任何壁纸上都清晰可读。
  static const Color background = Color(0xFF121318);

  /// 没有歌词时的占位文案。
  static const String emptyText = '暂无歌词';
}

/// 顶部提示浮层(`TopToast`)的结构尺寸与节奏。
///
/// 与 [AppEqualizer] 同理:这些是某个具体控件的尺寸,不是通用间距,
/// 混进 [AppSpacing] 会让"间距阶梯"失去含义。
abstract final class AppToast {
  /// 内容自适应宽度的上限。
  ///
  /// 短消息按内容收缩,长消息到这个宽度后换行——不再横贯整个宽屏窗口。
  static const double maxWidth = 420;

  /// 级别图标尺寸。
  static const double iconSize = 18;

  /// 淡入 / 淡出时长。
  static const Duration animationDuration = Duration(milliseconds: 200);

  /// 信息与成功提示的停留时长。
  static const Duration infoDuration = Duration(seconds: 3);

  /// 需要留意的提示的停留时长。
  static const Duration warningDuration = Duration(seconds: 4);

  /// 错误提示的停留时长:要够把一行报错读完。
  static const Duration errorDuration = Duration(seconds: 5);
}
