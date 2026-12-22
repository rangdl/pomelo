# dsh-Go 与 Pomelo UI 布局对比分析

> 参考项目：[ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go)（Flutter，跨 Android / iOS / HarmonyOS / Windows / Linux，AGPL-3.0）。
> 对比对象：Pomelo（Flutter，Android / iOS / Windows，当前 main）。
> 资料获取方式：dsh-Go 源码经代理下载 tarball 后本地解压逐文件阅读（压缩包在 `docs/` 之前截断，`app/lib/` 布局/主题/桌面壳层与 `app/test/landscape/` 完整），未执行其中代码；Pomelo 侧直接读取仓库内源码与文档。详细对比与优化方案见 [ui-constraints-optimization-plan.md](ui-constraints-optimization-plan.md)。
> 结论仅供设计参考，不构成直接照搬建议——两个产品形态（AI Agent 对话 vs 音乐播放器）差异较大。

---

## 1. 先说结论

| 维度 | dsh-Go | Pomelo |
|---|---|---|
| 布局判定输入 | 窗口宽 + **窗口高** + 当前内容（是否有会话） | `DeviceTier`（设备分级）+ `WidthBand`（宽度断点），纯窗口/平台输入 |
| 判定位置 | 壳层解析一次，通过 `AdaptiveChrome` 下发 | 壳层 `ResponsiveBuilder` + `ResponsiveScope`，页面用 `context.tier/band` |
| 宽屏结构 | rail / sidebar 二态切换 + 中间内容 + **右侧详情面板**，列宽纯函数求解 | 左侧导航（折叠 76 / 展开 208）+ 单栏内容；无右侧面板 |
| 详情页呈现 | 同一内容按窗口三态：page（手机）/ two-height sheet（中等）/ panel（宽屏） | 独立路由页，宽屏 `ShellDetailScaffold` 仅保留左侧导航 |
| 导航 | 桌面：自绘标题栏 + 可拖拽调宽侧栏；移动：抽屉手势 + rail | 桌面：左侧 `AppSideNavigation`；移动：底部玻璃胶囊导航 |
| 弹层 | 自定义 `GlassSurface` + `AppShape` 连续圆角；详情 sheet 支持半高/全高与手势速度 | `showAppModal` / `showAppConfirm` / `showSelectionSheet` 按 `windowClass` 分支 |
| 令牌 | `AppShape`（5 档 + pill）、`AppSpace`、`AppMotion`、`DshSurfaces` 多层材质、ThemePack 主题包 | `AppSpacing` / `AppRadius` / `AppText` / `AppLayout`，`tokens.dart` 单一来源 |
| 动效 | 时长分档 + 弹簧 + 跟手手势 + 减少动画降级 + fluid 灵动档 | 以 Flutter 默认/少量隐式动画为主，未见统一动效令牌 |
| 最大启发 | 列宽由**纯函数**求解、同一详情三态自适应、标题栏/浮层材质体系、桌面侧栏可拖拽调宽 | 已有更严格的响应式治理（规范 + CI 测试），缺的是右侧面板/内容自适应列与动效/材质体系 |

一句话总结：**Pomelo 的响应式“制度”更严（双轴 + 规范 + 架构测试），dsh-Go 的布局“形态”更丰富（三栏、内容自适应列宽、桌面原生壳层、材质与动效体系）。** 建议 Pomelo 优先借鉴 dsh-Go 的“纯函数列规划”和“详情多形态”思路，而不是照搬其信息架构。

---

## 2. dsh-Go 的 UI 布局体系

### 2.1 窗口分级：宽度 + 高度

文件：`app/lib/ui/shell/adaptive/adaptive_layout.dart`

```dart
enum WindowClass { compact, medium, expanded }
// mediumMin = 600, expandedMin = 840
// compactHeight = 480：高度不足时，无论多宽都按 compact 处理（手机横屏）
WindowClass.of(double width, [double height])
```

关键点：
- 采用 Material 3 窗口分级（600 / 840），但额外加了 **高度兜底**：`height < 480` 直接判 `compact`，因为手机横屏时宽度够但可用高度被状态栏/标题栏/输入条/键盘吃掉，分栏反而更差。
- 这是 Pomelo `WidthBand` 目前没有考虑的情况。Pomelo 的 `DeviceTier` 用 `shortestSide` 把手机横屏判为 `mobile`（交互正确），但 `WidthBand` 只看宽度，手机横屏（如 915×412）会落入 `sm`，布局层可能给出“小屏双栏/较宽限宽”的错误暗示。dsh-Go 的做法值得在 Pomelo 的 `WidthBand` 或布局层补一条“矮窗口降级”规则。

### 2.2 列规划是纯函数

文件：`adaptive_layout.dart` 中的 `AdaptiveLayout.resolve(...)`

```dart
factory AdaptiveLayout.resolve({
  required Size window,
  EdgeInsets padding,
  required bool hasSession,
  bool sidebarOpen = true,
  bool panelOpen = true,
})
```

规则：
1. 非 `expanded` → 全部折叠（手机布局）。
2. 右侧面板先让位：先算理想宽度 `windowWidth * 0.3`，吸附 4dp 网格，夹在 360–420；再减去 rail 与聊天最小宽度 400，得到可用宽度；低于 320 则不可用。
3. 侧栏展开条件：`inner - sidebarWidth(320) - chatComfort(600)` 要能容下“当前是否显示面板”的占位（按连续下界判断，避免 4dp 取整导致窗口变宽时侧栏反而折叠）。
4. 输出不可变对象：`left: LeftPane.{none,rail,sidebar}`、`panelWidth`、`panelAvailable`、`panelShown`、`sidebarFits`、`menuAction`、`detail: DetailPresentation.{page,sheet,panel}`。

值得借鉴：
- **所有列宽/显隐集中在一个纯函数里**，壳层、头部按键、详情打开方式都读同一个结果（`AdaptiveChrome` 下发）。Pomelo 目前壳层在 `AdaptiveAppShell` 里直接 `if (wide) ... else ...`，没有“中间内容宽度/右侧面板/内容最小宽度”的求解；未来若要加双栏（例如宽屏曲库列表 + 详情，或播放页左侧封面右侧歌词/队列），这套 `resolve` 结构很合适。
- **面板与侧栏的优先级明确**（面板先让位、侧栏再折叠），避免窄桌面窗口下三列互相挤压。
- **网格吸附 + 连续下界防抖**，对可拖拽调整窗口大小的桌面端很实用。

### 2.3 壳层结构：`AdaptiveScaffold` + `DesktopFrame`

- `AdaptiveScaffold`（`adaptive_scaffold.dart`）：
  - 用 `Stack` + `Positioned` 管理四列：body（中间）、panel（右）、rail（左折叠）、sidebar（左展开）。
  - body 永远保持同一 subtree，窗口尺寸/形态变化时滚动位置与草稿不丢。
  - 每列通过 `_Column` 包一层自己的 `MediaQuery`：列只看到自己接触到的系统 inset（左列拿 left inset，右面板拿 right inset，中间列两边都不拿），再通过 `BackdropFrame` 把列在整页背景中的位置告诉背景层。
  - rail ↔ sidebar 切换用 `AnimationController` 插值 `leftExtent`，面板用宽度动画；只有结构变化（换窗口尺寸/窗口级）时才 snap，折叠/展开走 `glide` 曲线。
- `DesktopFrame`（`app/lib/desktop/ui/desktop_frame.dart`）：
  - 桌面专属：40 高自绘标题栏（可拖窗口、右侧系统按钮），左侧可折叠/可拖拽调宽侧栏（最小宽度、拖过最小宽度再拉则折叠），侧栏右边缘 9px 拖拽热区。
  - 每个顶级 section（对话 / 蜂巢 / 设备 / Agent）各有**独立 Navigator**，页面在各自 section 内 push，切换 section 保留各自导航栈和状态（`_Layer` 用 `Offstage + TickerMode + 冻结 MediaQuery`）。
  - 最小窗口 880×600，记住窗口大小与位置。
- 移动端 `HomeShell`：抽屉用单个 `AnimationController` 驱动，手指跟手拖动（`DrawerDragRecognizer`），松手按速度走弹簧；右侧快速面板同理；有 `PopScope` 返回优先级（快速面板 > 多选 > 抽屉）。

### 2.4 页面框架：`AppPage`

文件：`app/lib/ui/shell/page_frame.dart`

- 二级页没有传统 AppBar 色块：左上角悬浮玻璃返回键，标题是内容区顶部的大标题（或 `hero` 详情头），滚动时大标题连续淡出、栏标题连续升起（无阈值跳变），顶部有羽化遮罩防止文字裸露在状态栏下。
- 宽屏内容限宽居中：`contentWidth = AppSpace.readingWidth(720)`，`sideFor(width)` 取 `max(sideInset, (width - 720)/2)`；顶栏按键仍贴窗口边缘。
- 统一 `AppPage.list(...)` 构造，所有二级页（设置、引擎、远程、诊断等）共用。

### 2.5 详情三态

文件：`detail_sheet.dart` / `open_detail.dart`

- `DetailPresentation.panel`（宽屏且有会话）：右侧常驻列，带 1px hairline 分隔。
- `DetailPresentation.sheet`（中等窗口）：两档高度底部弹层（半高/全高），拖拽跟手、弹簧落位、可点击把手切换；窗口旋转成宽屏时自动关闭 sheet 并切到 panel。
- `DetailPresentation.page`（手机）：普通推入页面。
- 入口统一 `openAdaptiveDetail(...)`，调用方只传 `page` / `sheet` 两个 builder。

### 2.6 视觉与动效体系

- **形状**（`shapes.dart`）：`AppShape` 五档 + pill，全部 `SquircleBorder` 连续圆角（6 / 10 / 14 / 20 / 28）；相邻档约 1.4 倍，用途固定。`Squircle` 还提供 clip/border。
- **间距**（`shapes.dart`）：`AppSpace` 2 / 4 / 8 / 12 / 16 / 20 / 24 / 32；页面 gutter 16，阅读宽 720。
- **材质**（`app_theme.dart` / `theme_style.dart`）：三条铁律——层次靠材质不靠阴影（M3 elevation 全 0）、细线是骨架（0.5–1px hairline）、连续圆角。区分 `DshSurfaces` 的 backdrop / chrome / sheet / card / pill 五层玻璃材质，支持“减少透明效果”回退为不透明。
- **主题包**（ThemePack）：用户/第三方可换配色、表面预设（glass / paper / flat / outlined / elevated）、圆角风格（squircle / round / bevel）、字体、组件样式，并有对比度保护 `sanitizeThemePackContrast`。
- **动效**（`motion.dart`）：`AppMotion` 分档——press 90ms / quick 160 / standard 240 / collapse 280 / emphasized 340 / sheetIn 380 / sheetOut 260 / slow 480 / breath 2400；弹簧 `pressSpring / layoutSpring / sheetSpring / flingSpring`；`AppMotion.settle` 支持接住手势速度；`rubberBand` 过拉；`reduced(context)` 响应系统“移除动画”，`of(context, duration)` 自动归零；`AppMotionScope` 控制 fluid 灵动档及 4 项精细动效（渐进模糊、文字扫光、乱序出场、动态工具栏）。

---

## 3. Pomelo 现状回顾

（依据 `ARCHITECTURE.md`、`docs/responsive-ui-spec.md` v3.1、`lib/shared/layout/adaptive_app_shell.dart`、`lib/app/detail_scaffold.dart`、`lib/shared/ui/tokens.dart`、`lib/shared/ui/page_bottom_inset.dart`）

### 3.1 响应式治理

- `packages/responsive_kit`：纯 Flutter SDK 依赖的框架包，`DeviceTier`（mobile / tablet / desktop / tv，按平台 + 最短边 + 宽度回退）+ `WidthBand`（xs / sm / md / lg，600 / 840 / 1200），`ResponsiveScope` 支持测试强制覆盖。
- 规范 v3.1 明确“两套正交体系、判定集中、不混用”，并有 `test/architecture/layer_rules_test.dart` 在 CI 中检查（分层、`StateProvider`、裸 `MediaQuery` 比较、底部留白写法等）。
- 页面层通过 `BandBuilder` / `TierBuilder` / `context.band` / `context.tier` 取值；迁移期保留 `WindowClass` 桥接。

### 3.2 壳层与页面

- `AdaptiveAppShell`（`shared/layout/`）：
  - `tier != mobile` → 左侧 `AppSideNavigation`（`band == sm` 折叠 76，否则展开 208）+ 右侧 AppBar + 内容，迷你播放条叠在内容底部。
  - `mobile` → AppBar + `Stack`（内容 + 底部迷你播放胶囊 + 玻璃导航胶囊）。
  - 壳层不 import feature，首屏/播放条由 `app/router.dart` 注入。
- `ShellDetailScaffold`（`app/detail_scaffold.dart`）：二级页在宽屏保留左侧导航，移动端全屏。
- 页面底部留白：`pageBottomPadding(context, ref, hasNavigation: ...)` 读取实测的 `FloatingInsets`（迷你播放胶囊/导航胶囊高度 + 间距 + 安全区 + 缓冲）。
- 导航胶囊：`floatingMaxWidth = 760`，`floatingSideInset = 12`，玻璃圆角 26。

### 3.3 令牌与主题

- `tokens.dart`：`AppSpacing`（4/8/12/16/24/32，page = 8）、`AppRadius`（badge 8 / card 12 / floating 16 / glass 26 / sheet 28）、`AppLayout`（sideNavExpanded 208 / sideNavCollapsed 76）、`AppText` 等。
- 主题：`lib/app/theme.dart` 双主题 + seed 主题色（6 色可换），玻璃效果主要用在底部导航/播放胶囊/播放页背景模糊。
- 弹层：`showAppModal` / `showAppConfirm` / `showSelectionSheet` 按 `windowClass` 分支（移动底部、桌面居中），输入框 ≤ 3 个的规则。
- 桌面：`player_shortcuts.dart` 全局快捷键；无自绘标题栏（走系统窗口装饰），无右侧面板；宽屏限宽由 `ContentFrame` 提供（`sm` 720 / `md`、`lg` 960），约 15 个列表/表单页已使用。

---

## 4. 逐项对比

### 4.1 响应式模型

| 项 | dsh-Go | Pomelo | 评价 |
|---|---|---|---|
| 断点 | 600 / 840（M3），加高度 < 480 判 compact | WidthBand 600 / 840 / 1200；DeviceTier 平台 + shortestSide | Pomelo 分得更细、交互/布局分离更彻底；dsh-Go 的**高度降级**是 Pomelo 缺口 |
| 判定纯函数 | `AdaptiveLayout.resolve` 综合窗口 + inset + 内容存在 + 用户偏好 | `resolveTier` / `resolveBand` 只吃窗口/设备输入；列规划在 widget 里 | Pomelo 纯函数只到“分级”，没到“列规划” |
| 内容自适应 | 有会话才显示面板，面板可用性依赖内容 | 无内容相关布局判断（页面自己决定） | 音乐场景可借鉴到“有正在播放时才给迷你播放条/播放页留位” |
| 用户偏好持久化 | sidebarOpen / panelOpen 持久化，启动 snap 不播动画 | 无（侧栏宽度由 band 固定） | 可选：桌面侧栏折叠偏好/宽度记忆 |
| 防抖 | 4dp 网格 + 连续下界判断，避免 resize 时抖动 | 断点离散切换 | 宽屏加列时值得采用 |

### 4.2 壳层与导航

| 项 | dsh-Go | Pomelo |
|---|---|---|
| 移动导航 | 抽屉（跟手手势）+ 可选 rail（宽屏折叠时） | 底部玻璃导航胶囊（3 项）+ 迷你播放胶囊 |
| 宽屏导航 | rail 68 / sidebar 320，桌面可拖拽调宽、拖过窄折叠 | 折叠 76 / 展开 208，按 band 自动切换，不可拖拽 |
| 多级结构 | 左栏 + 中栏（每 section 独立 Navigator）+ 右面板 | 左栏 + 单栏内容；二级页全屏推入（宽屏保留左栏） |
| 顶部 | 桌面自绘 40 高标题栏；移动页面内大标题 + 悬浮返回 | 标准 AppBar（首页自管三段式） |
| 返回处理 | 快速面板 > 多选 > 抽屉 的 PopScope 优先级 | 依赖路由返回 |

评价：dsh-Go 的壳层是“桌面优先的三栏应用框架”，Pomelo 是“移动优先 + 宽屏侧栏”的音乐播放器。**不建议**把抽屉/rail 搬进 Pomelo 移动端（底部玻璃胶囊已符合规范且更适合 3 个顶级入口）。可借鉴的是：
1. 桌面端**侧栏可拖拽调宽并持久化**（比固定 208 更符合桌面用户预期），以及拖拽时的 hairlines/热区处理。
2. 宽屏**内容限宽居中**（`AppPage` 式）：Pomelo 已有 `ContentFrame`（sm 720 / md、lg 960），可补一个带大标题/滚动淡出的统一页面框架，或至少核查未套 `ContentFrame` 的列表/表单页。
3. 桌面自绘标题栏**优先级低**：Pomelo 现走系统标题栏，改动涉及 Windows 原生窗口与最小尺寸，收益有限，暂不建议。

### 4.3 详情与多栏

dsh-Go 的“同一详情 page / sheet / panel 三态 + 统一入口”是本次对比中最值得 Pomelo 研究的点。Pomelo 当前场景：
- 歌单/专辑/歌手详情、插件管理、设置子页都是路由页；宽屏有 `ShellDetailScaffold` 保留左栏，但没有右侧面板。
- 播放页（Now Playing）按 `WidthBand` 做封面+歌词左右排（规范 §3），已具备类似“宽屏分栏”的雏形。

可考虑的方向（按收益排序）：
1. **宽屏双栏详情**：例如曲库（列表）在左、选中歌单/专辑详情在右；或搜索页左侧结果、右侧预览。需在壳层或页面级引入类似 `AdaptiveLayout` 的列规划，并明确最小内容宽度（如列表 320 + 内容 400）。
2. **中等窗口详情 sheet**：`WidthBand.sm`（600–840）目前可能直接全屏推入；两档高度 sheet（半高/全高）适合“歌单详情/队列”这类轻量面板，但要注意 Pomelo 现有弹层规则（输入框 ≤ 3 个）与 `showSelectionSheet` 的形态一致性。
3. **统一打开入口**：类似 `openAdaptiveDetail(page:, sheet:)`，让调用点不关心当前窗口形态。

### 4.4 视觉令牌与材质

| 项 | dsh-Go | Pomelo |
|---|---|---|
| 圆角 | 5 档 6/10/14/20/28 + pill，全部 Squircle 连续曲率 | badge 8 / card 12 / floating 16 / glass 26 / sheet 28，常规圆角 |
| 间距 | 2/4/8/12/16/20/24/32 + gutter 16 + readingWidth 720 | 4/8/12/16/24/32，page 8，floatingMaxWidth 760 |
| 材质层次 | backdrop / chrome / sheet / card / pill 五层 GlassStyle，统一细线，零 elevation | 玻璃主要用于底栏/播放胶囊/播放页背景，其余用卡片色 |
| 主题扩展 | ThemePack 可换配色/表面/圆角/字体/组件 + 对比度保护 | 6 种 seed 主题色 + 明暗模式 |
| 动效 | 完整 `AppMotion` 时长/弹簧/降级/灵动档 | 未集中定义动效令牌 |

评价：
- Pomelo 的 `tokens.dart` 已是唯一来源且有规范约束，**不建议**为了“像 dsh-Go”引入 Squircle 连续圆角（改动面大、跨平台渲染差异需验证，且现有 5 档圆角已够用）。
- 值得借鉴：**动效令牌**（至少把页面转场、弹层进出、按压反馈统一成 3–4 档时长 + 减少动画降级）；**页面级材质规范**（现在卡片/玻璃/细线规则散落在各组件，dsh-Go 的“三铁律”可写成 Pomelo 的 UI_DESIGN 补充条目）。
- `readingWidth 720` vs Pomelo `floatingMaxWidth 760` 接近，说明宽屏限宽的量级是合理的；Pomelo 可把“宽屏内容限宽”补成令牌并统一应用。

### 4.5 弹层与表单

- dsh-Go：自定义 `GlassSurface` 弹层 + `DetailSheet` 两档高度；有 `app_sheet.dart` 的 `SheetDismissScope` 统一拖拽关闭语义；弹层宽 640（普通）/ 阅读宽 + 24（详情）。
- Pomelo：`showAppModal` / `showAppConfirm` / `showSelectionSheet` 三入口按 `windowClass` 分支，规范明确移动底部、桌面居中、输入框 ≤ 3 个；弹层形态已统一，不需要改入口。
- 可借鉴：`SheetDismissScope` 式的“拖拽关闭与返回键统一语义”，以及两档高度 sheet 用于“队列/歌单预览”这类非表单面板（不违反输入框规则）。

### 4.6 可访问性与平台

- dsh-Go：`Semantics(header/button/selected)`、`TickerMode` 在隐藏/淡出时停 ticker、`Offstage` 隐藏层停绘制、`MediaQuery` 按列裁剪、系统“减少动画”与“减少透明”开关、桌面悬停/右键=长按/快捷键（Ctrl+K 等）。
- Pomelo：规范要求 `Semantics`、最小热区、焦点环、桌面快捷键（已有播放快捷键），`focus_highlight.dart` 存在；但缺少“隐藏层停 ticker/冻结 MediaQuery”“减少动画/减少透明”的全局开关。
- 可借鉴：`TickerMode` + `Offstage` 的节流做法（对宽屏多栏/后台页面有性能收益），以及 `AppMotion.reduced` 的统一接入。

---

## 5. 差距清单（Pomelo 相对 dsh-Go 的缺口）

按建议优先级排序：

| 优先级 | 缺口 | dsh-Go 对应实现 | 建议动作 |
|---|---|---|---|
| P1 | `WidthBand` 不看高度，手机横屏/矮窗口可能被当作宽布局 | `WindowClass.of` 的 `compactHeight = 480` | 在 `resolveBand` 或布局层加高度降级规则（需同步规范与测试） |
| P2 | `ContentFrame` 已存在但并非全量页面使用（列表/表单应套，网格页铺满） | `AppPage` 统一限宽 + 大标题淡出 | 核查未套 `ContentFrame` 的列表/表单页并补齐；`ContentFrame` 本身已有 |
| P1 | 动效无统一令牌与“减少动画”降级 | `AppMotion` + `AppMotion.of/reduced` | 在 `tokens.dart` 增 `AppMotion` 档位，统一转场/弹层/按压并接 `MediaQuery.disableAnimations` |
| P2 | 宽屏缺少“列表 + 详情”双栏/右侧面板能力 | `AdaptiveLayout.resolve` + `AdaptiveScaffold` | 先做纯函数列规划原型，再决定落在曲库/搜索哪个页面 |
| P2 | 中等宽度（sm）详情只有全屏页 | `DetailPresentation.sheet` 两档高度 | 为队列/歌单预览评估两档 sheet（不涉及 >3 输入框） |
| P2 | 桌面侧栏宽度固定、不可记忆 | `DesktopFrame` 拖拽调宽 + 偏好持久化 | 评估侧栏拖拽调宽与持久化（仅 desktop） |
| P3 | 主题仅 seed 色，无表面/圆角/字体扩展 | ThemePack + 对比度保护 | 视产品需要，不建议短期引入 |
| P3 | 自绘桌面标题栏、桌面多 section 独立导航栈 | `DesktopFrame` / `_Layer` | 与 Pomelo 信息架构不符，不建议照搬 |

---

## 6. 不建议照搬的部分

1. **抽屉 + rail + sidebar 三态导航**：Pomelo 移动端已有底部玻璃导航胶囊，符合 `DeviceTier` 规范；改成抽屉会破坏现有导航语义和测试。
2. **Squircle 连续圆角**：现有 `AppRadius` 5 档已覆盖且 `UI_DESIGN.md` 有约定，替换成本高、收益主观。
3. **ThemePack 主题包体系**：dsh-Go 的 ThemePack 服务于高度可定制的 AI 客户端；Pomelo 的 6 色 seed 主题已满足需求，且主题包会显著扩大测试面。
4. **自绘桌面标题栏与多 section 独立 Navigator**：Pomelo 是单栈 `go_router` 结构（两级 shell + 全屏子页），引入多 Navigator 会破坏现有路由与架构测试。
5. **详情面板常驻右侧**：音乐播放器的“详情”多为静态信息页，右侧面板对宽屏曲库可能有用，但需要产品层面确认，不应作为纯 UI 重构直接上。

---

## 7. 建议的落地顺序（若决定借鉴）

1. **先补制度缺口**（不改信息架构）：
   - `WidthBand` 高度降级规则 + 规范/测试更新；
   - 核查未套 `ContentFrame` 的列表/表单页（`responsive_kit` 已有，无需新造）；
   - `AppMotion` 动效令牌 + 减少动画降级。
2. **再做布局能力**：
   - 抽出 `resolveColumns(window, padding, ...)` 纯函数原型（可先放在 `responsive_kit`，用单测覆盖 dsh-Go 的边界案例：手机横屏、880 宽桌面、平板竖屏、窗口拖动）；
   - 选一个页面试点“列表 + 详情”双栏（建议曲库或搜索）。
3. **最后评估桌面增强**：侧栏拖拽调宽/记忆、窗口尺寸记忆、中等宽度两档 sheet。

---

## 8. 参考文件索引

dsh-Go：
- `app/lib/ui/shell/adaptive/adaptive_layout.dart` — 窗口分级与列规划纯函数
- `app/lib/ui/shell/adaptive/adaptive_scaffold.dart` — 多列壳层与列级 MediaQuery
- `app/lib/ui/shell/adaptive/adaptive_rail.dart` — 折叠 rail
- `app/lib/ui/shell/adaptive/detail_sheet.dart` — 两档高度详情弹层
- `app/lib/ui/shell/adaptive/open_detail.dart` — 详情三态统一入口
- `app/lib/ui/shell/page_frame.dart` — `AppPage` 页面框架
- `app/lib/ui/shell/home_shell.dart` — 抽屉/快速面板手势与 PopScope
- `app/lib/desktop/ui/desktop_frame.dart` — 桌面标题栏/侧栏/多 section 导航
- `app/lib/ui/theme/shapes.dart`、`app_theme.dart`、`theme_style.dart`、`motion.dart` — 形状/间距/材质/主题包/动效
- `docs/design/desktop.md` — 桌面端设计说明

Pomelo：
- `docs/responsive-ui-spec.md` — 响应式 UI 约束规范 v3.1
- `ARCHITECTURE.md` — 分层与自适应布局设计
- `UI_DESIGN.md` — 视觉设计规范
- `lib/shared/layout/adaptive_app_shell.dart`、`lib/app/detail_scaffold.dart`
- `lib/shared/ui/tokens.dart`、`lib/shared/ui/page_bottom_inset.dart`
- `lib/shared/settings/theme_color.dart` — 6 种主题色
- `packages/responsive_kit/lib/src/` — `tier.dart` / `band.dart` / `widgets/content_frame.dart` / `modals/adaptive_modal.dart`
