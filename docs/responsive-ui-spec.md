# 响应式 UI 约束规范 v3.2

> 适用范围：Flutter 应用；本规范由 Pomelo 抽取，框架层与业务解耦，可直接用于其它项目。
> 核心思想：**布局看宽度（WidthBand），交互看设备（DeviceTier）**。
> 版本：v3.2（v3.1 + 高度降级、横屏镜像安全区、动效令牌、弹层收敛）

---

## 0. 设计原则

1. **两套正交体系**：
   - `DeviceTier`（设备分级）：`mobile / tablet / desktop / tv`，决定**交互模型**（输入方式、导航形态、弹层形态、热区、提示、焦点）。
   - `WidthBand`（宽度断点）：`xs / sm / md / lg`，决定**布局粒度**（列数、限宽、单双栏、折叠侧栏、间距）。
2. **判定集中**：设备分级只能由框架 `resolveTier()` 得出，宽度断点只能由 `resolveBand()` 得出；页面、组件、主题不得自行判断宽度、平台或输入设备。
3. **不混用**：布局组件按 `WidthBand` 取值，交互组件按 `DeviceTier` 取值；同时受两者影响的组件用组合 builder 分别取值。
4. **框架零业务依赖**：框架只依赖 Flutter SDK；导航、浮层高度、主题令牌由宿主注入。
5. **可配置**：断点阈值、各档取值可在应用初始化时配置，方便其他项目复用。
6. **可测试**：所有判定为纯函数；任何页面可通过 `ResponsiveScope` 强制指定 `tier` / `band` 做测试与预览。
7. **TV 预留**：`tv` 为正式枚举值，所有 `switch` 必须覆盖；TV 检测、焦点、导航、令牌、清单配置列为后期补充。

---

## 1. 两套体系定义

### 1.1 DeviceTier（设备分级，管交互）

```dart
enum DeviceTier { mobile, tablet, desktop, tv }
```

| 分级 | 含义 | 典型设备 | 本期状态 |
|---|---|---|---|
| `mobile` | 手持手机 | Android / iOS 手机 | 已实现 |
| `tablet` | 平板 | Android 平板、iPad | 已实现 |
| `desktop` | 桌面系统窗口 | Windows / macOS / Linux | 已实现 |
| `tv` | 电视 / 遥控器设备 | Android TV、盒子 | 预留，后期补充 |

判定输入：

```dart
class TierInput {
  final double width;           // 当前窗口宽度（逻辑像素）
  final double shortestSide;    // 设备最短边（逻辑像素）
  final PlatformClass platform; // android / iOS / windows / macOS / linux / web / fuchsia
  final bool isTv;              // 宿主注入；v1 恒为 false
}

DeviceTier resolveTier(TierInput input);
```

判定优先级：

1. `isTv == true` → `tv`
2. 桌面平台（Windows / macOS / Linux）→ `desktop`
3. 移动平台且 `shortestSide ≥ 600` → `tablet`
4. 其余移动平台 → `mobile`
5. 未知平台（web / fuchsia）回退：`width ≥ 1200` → `desktop`，`width ≥ 600` → `tablet`，否则 `mobile`

说明：
- 手机横屏（宽 800、最短边 390）仍是 `mobile`。
- 桌面窗口拖窄（宽 500）仍是 `desktop`，布局自动退化为单栏，桌面交互保留。
- 平板竖屏（宽 768、最短边 768）为 `tablet`。

### 1.2 WidthBand（宽度断点，管布局）

```dart
enum WidthBand { xs, sm, md, lg }
```

默认阈值（可配置）：

| 档位 | 宽度范围 | 典型场景 |
|---|---|---|
| `xs` | `< 600`，或**高度 `< 480`** | 手机竖屏、桌面窄窗、手机横屏 |
| `sm` | `600 ≤ 宽 < 840` | 小平板 |
| `md` | `840 ≤ 宽 < 1200` | 平板横屏、小桌面窗口 |
| `lg` | `≥ 1200` | 大桌面、宽屏平板 |

```dart
class ResponsiveBreakpoints {
  const ResponsiveBreakpoints({
    this.sm = 600,
    this.md = 840,
    this.lg = 1200,
    this.compactHeight = 480,
  });
  final double sm;
  final double md;
  final double lg;
  final double compactHeight;
}

WidthBand resolveBand(
  double width,
  ResponsiveBreakpoints bp, {
  double height = double.infinity,
});
```

说明：
- 宽度档由宽度决定，另加**高度兜底**：`height < compactHeight`（默认 480）时无论多宽都落为 `xs`。手机横屏（如 915×412）宽度够但可用高度不足，应走单栏/上下排；`DeviceTier` 仍为 `mobile`，交互形态不变。
- 阈值集中在配置里，页面禁止写死 `600 / 840 / 1200 / 480`。
- 局部高度约束（播放页矮窗口、弹层最大高度）允许用 `LayoutBuilder` 约束驱动，不算裸断点比较。

---

## 2. 可复用框架结构

### 2.1 包结构

```
packages/responsive_kit/
  lib/responsive_kit.dart
  lib/src/tier.dart              # DeviceTier、TierInput、resolveTier
  lib/src/band.dart              # WidthBand、ResponsiveBreakpoints、resolveBand
  lib/src/config.dart            # ResponsiveConfig（阈值、取值、宿主注入）
  lib/src/scope.dart             # ResponsiveScope（InheritedModel，支持强制覆盖）
  lib/src/context.dart           # context.tier / context.band / context.metrics
  lib/src/widgets/
    tier_builder.dart            # TierBuilder
    band_builder.dart            # BandBuilder
    responsive_builder.dart      # ResponsiveBuilder（同时给 tier + band）
    responsive_value.dart        # ResponsiveValue<T>（按 tier 或按 band 解析）
    content_frame.dart           # ContentFrame（限宽居中）
    adaptive_grid.dart           # AdaptiveGrid（列数 / 委托）
  lib/src/modals/
    adaptive_modal.dart          # showAdaptiveModal / Confirm / Selection / Panel
  lib/src/insets/
    adaptive_insets.dart         # AdaptiveInsets.bottom()
    side_insets.dart             # MirroredSideInsets / SideSafeArea / sideInsetFor
  lib/src/layout/
    column_plan.dart             # ColumnPlan（纯函数列规划原型）
  lib/src/focus/
    focus_highlight.dart         # 键盘焦点环；TV 焦点扩展点
  test/                          # 框架自身单测
```

### 2.2 依赖与装配

- 框架只依赖 `flutter/widgets`、`flutter/material`。
- 应用内可再包一层 `lib/shared/responsive/` 做令牌绑定（`AppSpacing`、`AppRadius`、主题色等），业务页面只 import 这一层。
- 宿主通过 `ResponsiveScope` 注入：
  - `ResponsiveConfig`（断点阈值）；
  - 导航栏构建器（按 tier）；
  - 浮层贡献项（迷你播放胶囊高度、导航高度）；
  - 主题令牌；
  - `TvDetector`（v1 返回 false）。

### 2.3 公共 API

```dart
// 分级与断点
DeviceTier resolveTier(TierInput input);
WidthBand resolveBand(double width, ResponsiveBreakpoints bp, {double height = double.infinity});

// 上下文
extension ResponsiveContext on BuildContext {
  DeviceTier get tier;
  WidthBand get band;
  WidthBand bandForSize(Size size);
  ResponsiveMetrics get metrics; // tier、band、width、height、shortestSide、orientation、textScale
  bool get isMobile; bool get isTablet; bool get isDesktop; bool get isTv;
  bool get isWideLayout;         // band == md || band == lg
}

// 组件
TierBuilder(builder: (context, tier) => ...);
BandBuilder(builder: (context, band) => ...);
ResponsiveBuilder(builder: (context, tier, band) => ...);
ResponsiveValue<T>(mobile: ..., tablet: ..., desktop: ..., tv: ...).resolveTier(context);
ResponsiveValue<T>(xs: ..., sm: ..., md: ..., lg: ...).resolveBand(context);
ContentFrame(maxWidth: ..., child: ...);
AdaptiveGrid.columns(context);   // 按 band 取列数
AdaptiveGrid.delegate(context);

// 弹层（按 tier 分流）
showAdaptiveModal<T>(...);       // 支持 scrollable / forceDialog / mobileHeightFactor（仅 mobile）/ maxHeightFactor（mobile sheet + 桌面对话框）
showAdaptiveCustomDialog<T>(...); // 自定义弹层；maxHeightFactor 同样对 mobile sheet 与桌面对话框生效
showAdaptiveConfirm<T>(...);
showAdaptiveSelection<T>(...);
showAdaptivePanel<T>(...);       // 长内容：右侧面板；mobileHeightFactor / maxHeightFactor 仅移动端 sheet 生效

// 底部留白
AdaptiveInsets.bottom(context);  // 宿主贡献项 + 安全区 + 末行缓冲

// 横屏安全区镜像
MirroredSideInsets(child: ...);  // 左右 inset 镜像为 max(left, right)
sideInsetOf(context);            // 单侧应留的横向安全区

// 焦点（键盘优先，TV 扩展点）
FocusHighlight(child: ...);
```

---

## 3. 职责划分：谁用哪套

| 决策类型 | 依据 | 示例 |
|---|---|---|
| 媒体网格列数 | WidthBand | xs 3 / sm 4 / md 5 / lg 6 |
| 表单/列表限宽 | WidthBand | xs 满宽，sm 720，md/lg 960 |
| 单栏 / 双栏 | WidthBand | md 起可双栏 |
| 播放页封面+歌词左右排 | WidthBand | md/lg 左右排，xs/sm 上下排 |
| 侧栏折叠/展开 | WidthBand | sm 折叠 76，md/lg 展开 208 |
| 页面边距、分组间距 | WidthBand | 窄屏 8，宽屏可加大 |
| 底部留白 | WidthBand + 壳层贡献 | 由 band 决定底栏/侧栏，浮层高度由壳层注入 |
| 导航形态 | DeviceTier | mobile 底栏，tablet/desktop 侧栏，tv 顶部（预留） |
| 弹层形态 | DeviceTier | mobile 底部 sheet，tablet/desktop 对话框/右侧面板，tv 对话框 |
| 长内容呈现方式 | DeviceTier（宽时用面板） | mobile 底部 sheet，desktop 右侧面板 |
| 图标按钮 tooltip / 悬停态 | DeviceTier | desktop 必须，mobile 不需要 |
| 最小点击热区 | DeviceTier | mobile/tablet 44，desktop 32，tv 48 |
| 焦点环 / 遥控器焦点 | DeviceTier | desktop 键盘操作时显示，tv 常驻 |
| 快捷键 | DeviceTier | desktop 必须支持核心操作 |

**硬规则**：
1. 禁止用 `DeviceTier` 决定布局列数/单双栏/限宽（桌面窄窗、平板旋转会错）。
2. 禁止用 `WidthBand` 决定交互形态（大平板不该弹桌面对话框，小桌面窗口不该弹手机底部 sheet）。
3. 同时受两者影响时用 `ResponsiveBuilder` 分别取 `tier` 和 `band`。

---

## 4. 布局约束（按 WidthBand）

| 维度 | xs（<600） | sm（600–839） | md（840–1199） | lg（≥1200） |
|---|---|---|---|---|
| 内容最大宽度（列表/表单） | 满宽，左右 8 | 720 居中 | 960 居中 | 960 居中 |
| 媒体网格列数 | 3 | 4 | 5 | 6 |
| 单/双栏 | 单栏 | 单栏 | 可双栏 | 可双栏 |
| 侧栏 | 不显示（由 tier 决定底栏） | 折叠 76 | 展开 208 | 展开 208 |
| 播放页布局 | 上下（封面在上，歌词在下） | 上下 | 左右 | 左右 |
| 页面边距 | 8 | 12 | 16 | 16 |

**硬规则**：
1. 页面层禁止做“我是桌面所以留侧栏”这类壳层决策；导航由壳层按 `tier` 渲染，宽度由壳层按 `band` 决定折叠。
2. 超宽窗口的列表/表单必须用 `ContentFrame`；网格页铺满，不套限宽。
3. 网格列数必须走 `AdaptiveGrid`，禁止写死 `crossAxisCount`。
4. 底部留白必须走宿主封装 `pageBottomPadding(context, ref, hasNavigation: ...)`（内部调用框架 `computeBottomInset` / `AdaptiveInsets.bottom`），禁止写死常量；框架内部按“宿主声明的浮层贡献项 + 安全区 + 末行缓冲”累加，且每项贡献必须与实际组件高度一致（用测试锁定）。
5. 弹层内禁止写死滚动容器高度（如 `SizedBox(height: 460)`）；高度由内容约束、`mobileHeightFactor`（固定比例）或 `maxHeightFactor`（上限语义，内容短时按内容高度收缩）驱动（框架底部 sheet 恒为 `isScrollControlled: true`，不再向调用方暴露该参数）。
6. 媒体网格列数映射为默认值，应用可通过 `ResponsiveConfig` 覆盖（例如 TV 预留 5 列）。

---

## 5. 交互约束（按 DeviceTier）

| 维度 | mobile | tablet | desktop | tv（预留） |
|---|---|---|---|---|
| 输入方式 | 触摸 | 触摸为主，可外接键盘 | 鼠标 + 键盘 | 遥控器 |
| 导航形态 | 底部玻璃胶囊 | 左侧折叠图标栏 | 左侧展开侧栏（窄窗折叠） | 顶部或左侧焦点导航，禁玻璃 |
| 弹层默认 | 底部 sheet，恒可滚动 + 拖拽条 | 居中对话框 | 居中对话框 / 右侧面板 | 居中对话框 + 焦点 |
| 长内容 | 底部 sheet 或子页面 | 右侧面板（宽时） | 右侧面板 | 右侧面板（预留） |
| 最小热区 | ≥ 44×44（推荐 48） | ≥ 44×44 | ≥ 32×32 | ≥ 48×48 + 焦点环 |
| 图标按钮提示 | 需 `semanticLabel` | 需 `semanticLabel` | **必须** `tooltip` + 悬停态 | 焦点展开文字 |
| 右键/长按菜单 | 长按 | 长按 | 右键 + 长按 | 遥控器菜单键 |
| 快捷键 | 可选 | 可选 | 必须支持核心操作 | 媒体键映射（预留） |
| 焦点环 | 不适用 | 键盘操作时显示 | 键盘操作时显示 | 必须常驻可见 |
| 依赖 hover 的信息 | 禁止 | 禁止 | 允许，但需有非 hover 入口 | 禁止 |
| 玻璃/模糊 | 底栏 + 迷你播放胶囊 + 播放页背景模糊 | 迷你播放胶囊 + 播放页背景模糊 | 迷你播放胶囊 + 播放页背景模糊 | 禁用 |

**硬规则**：
1. 所有可交互元素必须是可聚焦组件（`InkWell` / `Button` / `FocusableActionDetector`）；禁止只用 `GestureDetector` 作为唯一入口。
2. 纯图标按钮必须有 `tooltip`；移动端同时补 `semanticLabel`。
3. 导航项、Tab、开关必须有 `Semantics(button/selected)` 状态；选中态不能只靠颜色区分。
4. 禁止依赖触摸手势作为唯一操作路径（下滑关闭、滑动删除、长按菜单都要有按钮或键盘替代）。
5. TV 焦点模型预留：`FocusHighlight` 统一提供焦点样式，页面不得自写；方向键遍历、返回键关闭、关闭后焦点还原列为后期补充。

### 5.1 桌面端交互清单（`DeviceTier.desktop`；tablet 外接键盘时按能力启用）

| 类别 | 要求 |
|---|---|
| 图标按钮 | 全部有 `tooltip`；悬停有反馈 |
| 悬停态 | 列表行/卡片/按钮有 hover 视觉与 `SystemMouseCursors.click` |
| 右键菜单 | 歌曲行、歌单/专辑/榜单卡、队列行、插件项提供统一右键菜单（移动端长按复用同一菜单项） |
| 键盘 | Tab 顺序合理、焦点环可见、Enter 激活、Esc 关闭弹层/面板、方向键在列表/网格移动；输入框聚焦时不误触全局快捷键 |
| 滚动 | 显示可拖动 `Scrollbar`；滚轮/拖动/回弹（已有） |
| 拖拽 | 排序列表支持鼠标拖动 + 键盘操作 |
| 窗口 | 最小窗口尺寸限制；记住窗口位置/大小（已有） |
| 文本 | 输入框复制/粘贴/全选正常；长文本悬停显示完整内容（可选） |

**移动端/平板**：不显示 tooltip（用 `semanticLabel`），长按替代右键；不做悬停态。

---

## 6. 弹层与表单约束

1. 统一入口：`showAdaptiveModal`（表单/内容）、`showAdaptiveConfirm`（确认）、`showAdaptiveSelection`（单选）、`showAdaptivePanel`（长内容侧栏）；禁止页面直接调 `showDialog` / `showModalBottomSheet`。
2. 弹层内容必须可滚动；mobile 底部 sheet 恒 `isScrollControlled: true`；禁止写死高度。列表型弹层需要用比例限制高度时，用框架的 `mobileHeightFactor`（仅移动端 sheet、固定比例，如评论列表 `AppLayout.mobileListSheetHeightFactor` = 0.72）或 `maxHeightFactor`（上限语义，移动端 sheet 与桌面居中对话框都生效，如队列/选项列表/设备选择/歌词选择），不要自己包 `LayoutBuilder + SizedBox(height: maxHeight * 比例)`；`showAdaptivePanel` 的桌面右侧面板仍按规范全高，不受这两个参数影响。
3. 输入框数量上限（按 `DeviceTier`）：
   - `mobile`：弹层内 ≤ 3；
   - `tablet` / `desktop`：弹层内 ≤ 5；
   - 超过上限，或数量由插件/数据动态决定 → 独立子页面；
   - `tv`：预留，默认避免文本输入，需要时调起屏幕键盘。
4. 带轮询/多步骤状态的专用弹层若要保留自定义实现，必须登记为规范例外并说明理由。

### 6.4 例外清单

> **例外：插件登录弹层（`plugin_detail_screen.dart` → `LoginDialog`）**
> 原因：内部是带扫码轮询、多步骤状态与动态字段的专用状态机，且自己订阅 runtime provider 防止轮询期间被回收；套 `showAppModal` 会破坏其对 context 的假设。
> 约束：
> 1. 必须是居中对话框（mobile 例外也居中，不套底部 sheet）；
> 2. 内容必须可滚动；
> 3. 字段数量动态且可能 > 上限时，登录表单本身应改为独立子页面，弹层只承载扫码/授权等固定步骤；
> 4. 新增同类例外必须写进本清单并说明理由，禁止只写在代码注释里。

5. 弹层打开时自动聚焦首个合理项；关闭后焦点回到触发控件（desktop / tv 必须，mobile 可选）。

---

## 7. 视觉与令牌约束

1. **令牌唯一来源**：间距、圆角、字号、图标尺寸、结构尺寸全部来自 `tokens.dart`；新增值先加令牌，再登记文档。
2. **间距阶梯**：4 / 8 / 12 / 16 / 24 / 32。
3. **圆角阶梯**：8（徽章/标签）/ 12（卡片/输入框/封面）/ 16（浮动卡）/ 26（玻璃胶囊）/ 28（弹层顶角）；禁止表外圆角。
4. **字号**：下限 12（mobile / tablet / desktop），TV 预留 18；禁止表外字号；日志等特殊场景在 tokens 登记专用组。
5. **颜色**：
   - 唯一强调色 `primary`；危险操作 `error`；
   - 禁止 `tertiary` / `secondary` 表达状态或分类；
   - 禁止页面手写 `Color(0x…)`；
   - `AppOverlay` 令牌组：`scrim`、`coverShadow`、`onMediaHigh / Medium / Low / Disabled`，用于沉浸页/图片上文字。
   - **例外**：`error_placeholder` 的暗红系颜色为“release 下不依赖主题的 ErrorWidget 刻意设计”，收进 `AppErrorPlaceholder` 令牌组并保留，不散落字面量。
6. **阴影与分层**：
   - 静态卡片、分组、列表：`elevation: 0`，靠 `surfaceContainerHigh` 与背景差分层；
   - 瞬态浮层（拖拽代理、弹出菜单、音量/倍速浮层、对话框）：统一使用 `AppElevation.floating` 令牌，禁止手写 `BoxShadow`。
7. **玻璃/模糊例外（保留播放页背景模糊）**：
   - `mobile`：底部导航胶囊、迷你播放胶囊、播放页封面背景模糊（`BlurredBackdrop`）；
   - `tablet` / `desktop`：迷你播放胶囊、播放页封面背景模糊；
   - `tv`：禁用玻璃/模糊（预留）；
   - 播放页背景模糊必须走共享组件 `BlurredBackdrop`，禁止页面自行 `ImageFiltered` / `BackdropFilter`；
   - 除以上登记项外，禁止新增任何玻璃/模糊效果。
8. **图片**：封面一律 `BoxFit.cover` + 圆角裁剪，走共享封面组件；列表长文本单行 `maxLines: 1` + `ellipsis`。
9. **深色主题**：所有令牌提供 light / dark 两套；沉浸页与图片上文字对比度达标。
10. **结构尺寸令牌（新增 `AppLayout`）**：

```dart
abstract final class AppLayout {
  static const double sideNavExpanded = 208;
  static const double sideNavCollapsed = 76;
  static const double modalWidthDesktop = 480;
  static const double panelWidthDesktop = 420;
  static const double playerCoverMax = 320;
  static const double statusLineHeight = 16;
  static const double contentMaxWidth = 960;
  static const double contentMaxWidthTablet = 720;
  static const double mobileListSheetHeightFactor = 0.72;
  static const double mobileSheetMaxHeightFactor = 0.8;
  static const double stepperButtonSize = 44;
  static const double stepperValueMinWidth = 64;
  static const double searchSuffixWidth = 96;
}
```

页面禁止再写 76/208/400/460/320 等结构数字；确需新值先加 `AppLayout` 并登记文档。

11. **动效令牌**：
   - 显式动画的时长与曲线统一来自 `lib/shared/ui/motion.dart` 的 `AppMotion`：press 90 / quick 160 / standard 240 / emphasized 320 / sheetIn 320 / sheetOut 220；曲线 `standardCurve`（easeOutCubic）。
   - 必须经 `AppMotion.of(context, duration)` 取时长；系统开启「减少动画」（`MediaQuery.disableAnimations`）时归零，循环动画用 `AppMotion.reduced(context)` 停在静止帧。
   - 例外：用户可调的风格预设（`NavAnimationStyle` 5 档时长）、Toast 停留时长、歌词/进度/轮询等数据驱动时长不算动效令牌。
   - 新增架构测试禁止在动画参数位置出现裸 `Duration(milliseconds:)` 字面量。

---

## 8. 共享组件契约

| 组件 | 职责 | 分级行为 |
|---|---|---|
| `TrackTile` | 歌曲行唯一组件 | 触摸热区 ≥ 44；desktop 加悬停 + 右键/长按菜单；tv 预留可聚焦 |
| `SettingsItem` | 设置行 | desktop 支持行内下拉（`SettingsSelect`）；其余同 |
| `StepperSettingItem` | 数值类设置行（`[−] 数值 [+]`，长按连续、边界禁用） | 全分级一致，44 热区 |
| `SectionHeader` / `GroupCard` | 分组列表骨架 | 全分级一致 |
| `PosterCard` | 媒体网格卡 | 列数由 `AdaptiveGrid` 决定 |
| `EmptyState` | 空状态 | 全分级一致 |
| `TopToast` | 轻提示唯一入口 | 右上角、内容自适应宽度（上限 420）；禁止 `showSnackBar` |
| `AdaptiveModal` 系列 | 弹层唯一入口 | 按 `DeviceTier` 选底部 sheet / 居中对话框 / 右侧面板 |
| `FocusHighlight` | 焦点/键盘焦点环 | desktop 键盘操作时显示；tv 预留常驻 |
| `CoverImage` | 封面图 | 统一解码宽度、圆角、占位/错误态；装饰封面加 `excludeFromSemantics` |

**统一规则**：
- 设置/配置/表单页的行**必须是 `SettingsItem`**；开关类用 `SettingsItem(showChevron: false, trailing: Switch)`；禁止 `SwitchListTile`、`CheckboxListTile`、自绘 `ListTile` 作为设置行。
- 歌曲/音频条目唯一 `TrackTile`；队列行、兜底链条目等复用 `TrackTile` 或为其提供插槽变体，不另写裸 `ListTile`。
- 空状态唯一 `EmptyState`；禁止 `Center(Text(...))`。
- 筛选/标签：统一纯文字横排（选中 `primary` + `w600`），或 `SettingsSelect` 下拉；**禁止 `ChoiceChip` / `FilterChip`**；标签云/多选展示才用 `Chip`（样式走 `chipTheme`）。

**组件声明要求**：每个共享组件标注——最小热区、哪些分级形态变化、是否可聚焦、是否依赖 hover、吃 `tier` 还是 `band`。

---

## 9. 平台能力分支约束

1. **禁止**按平台做视觉/布局分支（例如 `Platform.isIOS ? 'Menlo' : 'monospace'`）。
2. **允许**按平台做能力分支（文件选择、分享、安全区、窗口控制、TV 检测），但必须封装在 `shared/platform/` 适配层，页面层不得直接出现 `Platform.is*`。
3. 设备形态判断优先用 `DeviceTier`；只有真正与系统能力相关的才走平台适配器。
4. TV 检测器接口先定义（`TvDetector`），v1 默认返回 false，后期接入 Android TV 时替换实现。
5. **横屏安全区镜像**：应用根部用 `MirroredSideInsets` 把 `MediaQuery` 的左右系统 inset 镜像为 `max(left, right)`（iOS 横屏惯例），避免横屏挖孔/导航条只在一侧时居中内容偏移；页面层不自行处理横向 cutout，需要留边时用 `sideInsetOf(context)`。

---

## 10. 底部留白实测（补丁 5）

- 新增 `FloatingInsetsController`（框架层）：
  - 壳层把迷你播放胶囊、导航胶囊的实际渲染高度（`GlobalKey` + `RenderBox.size.height` 或 `LayoutBuilder` 上报）写入控制器；
  - `AdaptiveInsets.bottom(context)` = 实测播放胶囊高度 + 实测导航高度 + 浮层间距 + 安全区 + 末行缓冲（12）；
  - 浮层隐藏时高度为 0，不额外留白；
  - 不再使用 `AppSpacing.miniPlayerHeight = 62` 常量估算；删除 `bottomInsetFor` 中重复的 `floatingStackGap` 与多余 `md`。
- 测试：
  - 浮层高度变化 → 底部留白同步变化；
  - 无播放/无导航 → 只留安全区 + 缓冲；
  - 宽屏（侧栏导航）→ 不含底部导航高度。

---

## 11. 测试与 CI 守卫

框架包自带测试（零业务依赖）：

1. `resolveTier` 表驱动：手机竖/横屏、Android 平板（sw600）、iPad、Windows 窄窗、macOS、未知平台、TV 标志。
2. `resolveBand` 边界：599/600、839/840、1199/1200；自定义阈值配置。
3. `AdaptiveGrid` 列数、`ContentFrame` 限宽、`AdaptiveInsets` 纯函数累加。
4. 弹层形态：各 `DeviceTier` 下 `showAdaptiveModal` 选中的呈现方式。
5. `ResponsiveScope` 强制覆盖 `tier` / `band` 在测试中生效。

应用层架构测试（`test/architecture/layer_rules_test.dart`、`test/architecture/ui_rules_test.dart`）新增：

1. 页面层禁止裸 `MediaQuery` 尺寸比较。
2. 页面层禁止直接 `Platform.is*`（白名单仅 `shared/platform/`）。
3. 禁止业务层裸调 `showDialog` / `showModalBottomSheet` / `showSnackBar`。
4. 禁止 `ChoiceChip` / `FilterChip`。
5. 禁止页面写死底部留白常量。
6. 所有 `IconButton` 必须有 `tooltip`。
7. 弹层内禁止写死 `SizedBox(height: ≥ 300)`。
8. 所有 `switch (DeviceTier)` 必须覆盖 `tv`（Dart exhaustive switch + lint）。
9. 所有 `switch (WidthBand)` 必须覆盖四档（Dart exhaustive switch + lint）。
10. 禁止 `SwitchListTile` / `CheckboxListTile`（设置行必须 `SettingsItem`）。
11. 禁止 `ImageFiltered` / `BackdropFilter` 出现在共享组件与播放页背景之外。
12. 禁止旧 `WindowClass` 在阶段 2 后被引用。
13. 禁止在动画参数位置写裸 `Duration(milliseconds:)` 字面量（白名单：`shared/ui/motion.dart`、`shared/layout/nav_bar_capsule.dart`）（`ui_rules_test.dart`）。
14. 弹层实现只允许出现在 `lib/shared/widgets/adaptive_dialog.dart` 与 `selection_sheet.dart`（薄封装，委托框架 `showAdaptive*`）（`ui_rules_test.dart`）。

---

## 12. 旧实现迁移映射（Pomelo）

| 旧 API / 概念 | 新约束 |
|---|---|
| `WindowClass.compact` | `DeviceTier.mobile` |
| `WindowClass.medium` | 不再作为分级：交互按 `tier`，布局按 `band`（sm） |
| `WindowClass.expanded` | 不再作为分级：布局按 `band`（md/lg），交互按 `tier` |
| `context.windowClass` | `context.tier`（交互）+ `context.band`（布局） |
| `WindowClassBuilder` | `TierBuilder` / `BandBuilder` / `ResponsiveBuilder` |
| `mediaGridColumns(windowClass)` | `AdaptiveGrid.columns(context)` |
| `CenteredMaxWidth` | `ContentFrame` |
| `showAppModal` / `showAppConfirm` / `showSelectionSheet` / `showAppPanel` | 宿主薄封装，委托框架 `showAdaptiveModal` / `showAdaptiveConfirm` / `showAdaptiveSelection` / `showAdaptivePanel`；`showAppPanel` 自动按 tier 分流（桌面右侧面板 / 移动端底部 sheet / tv 居中对话框），调用方不再自行判断 tier；旧名 `showRightPanel` 保留为 `@Deprecated` 别名一个版本，之后删除 |
| `pageBottomPadding` | `pageBottomPadding` 是宿主封装，公式收敛在框架 `computeBottomInset`；`AdaptiveInsets.bottom(context)` 留给不依赖 Riverpod 的场景 |
| 播放页 `windowClass == expanded` 判断 | 分栏用 `context.band`（md/lg）；桌面交互用 `context.isDesktop` |

**迁移原则**：旧名先保留别名，页面逐个替换；替换完删除旧 API 和旧测试。

---

## 13. 实施阶段

| 阶段 | 内容 |
|---|---|
| 0 | 建 `packages/responsive_kit`：`DeviceTier` + `WidthBand`、配置、Scope、Builder、ContentFrame、AdaptiveGrid、弹层入口、Insets 纯函数 + 框架自测 |
| 1 | Pomelo 接入：壳层按 `tier` 选导航、按 `band` 定折叠；弹层、底部留白、网格、限宽迁移；旧名别名 |
| 2 | 约束收敛：tokens 补 `AppOverlay` / `AppElevation` / 日志字号 / `AppLayout`；修阴影、ChoiceChip、tertiary、裸弹窗；补架构测试 |
| 3（后期） | TV 实现：`TvDetector`、焦点组件与焦点还原、TV 导航形态、TV 密度与令牌、Android leanback 清单/banner、TV 测试 |

---

## 14. 验收清单

- [x] 全项目只有 `DeviceTier` 与 `WidthBand` 两套体系，无第二套断点名称。
- [x] 页面层无 `MediaQuery.sizeOf` 裸比较、无 `Platform.is*`、无裸 `showDialog` / `showModalBottomSheet` / `showSnackBar`。
- [x] 布局值全部按 `band` 取，交互形态全部按 `tier` 取，无交叉误用。
- [x] 所有页面底部留白走 `AdaptiveInsets.bottom`，公式有单测，浮层高度与声明一致。
- [x] 网格列数、内容限宽、弹层形态全部由框架 API 决定。
- [x] 纯图标按钮全部有 `tooltip`；导航/Tab 有选中语义。
- [x] 颜色/圆角/字号/间距无表外值；沉浸页颜色走 `AppOverlay`；瞬态浮层阴影走令牌。
- [x] 弹层输入框数量符合分级上限；动态表单已改为子页面。
- [x] 播放页背景模糊走 `BlurredBackdrop` 共享组件，且已登记为例外。
- [x] 设置页全部使用 `SettingsItem`（含开关行），无 `SwitchListTile`/自绘行。
- [x] 结构尺寸全部来自 `AppLayout` 令牌。
- [x] 底部留白由浮层实测高度驱动，无 `miniPlayerHeight` 常量依赖。
- [x] 插件登录弹层已登记例外且满足约束。
- [x] 桌面端补齐 tooltip、悬停、右键菜单、焦点环、滚动条。
- [ ] 旧 `WindowClass` API 已在阶段 2 移除。（页面已无引用；`window_class.dart` 桥接文件与测试保留，待阶段 2 收尾删除）
- [x] `flutter analyze` 零 issue，架构测试覆盖新增规则；`flutter test` 除既有 `test/proxy/concurrent_range_cache_test.dart` 并发用例失败外全绿。
- [x] TV 分支在枚举与 switch 中完整存在；TV 实现项明确列为后期。
- [x] `WidthBand` 高度降级（`height < 480` → `xs`）有单测；横屏镜像安全区接入根部并有单测。
- [x] 动效统一走 `AppMotion`，响应系统「减少动画」；架构测试禁止裸时长字面量。
- [x] 弹层入口收敛：`lib/` 内弹层实现只保留薄封装，调用方不再自行判断 `tier != mobile`。
