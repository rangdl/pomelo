# UI 约束优化方案（对照 dsh-Go 源码详细对比）

> 日期：2026-12-21
> 对照源码：`ccch1mneyyy/dsh-Go` main（经代理下载 tarball 后解压到本地逐文件阅读；压缩包在 `docs/` 之前截断，但 `app/lib/` 下布局、主题、桌面壳层与 `app/test/landscape/` 均完整）。
> 前序文档：[dsh-go-ui-layout-analysis.md](dsh-go-ui-layout-analysis.md)（第一版概览）。
> 本文目标：在逐文件对照的基础上，给出 **Pomelo 响应式 / 视觉 / 动效约束的修订方案**（规范 v3.2 + `responsive_kit` + `tokens.dart` + 架构测试），按阶段可落地。

---

## 0. 一句话结论

Pomelo 的响应式**治理框架**（双轴 + 规范 + CI 文本守卫）已经比 dsh-Go 更成体系；真正缺的是三块**行为约束**：

1. **高度不参与布局判定**——手机横屏（如 915×412）会落进 `WidthBand.md`，拿到「可双栏 / 960 限宽 / 侧栏展开」的布局语义。
2. **动效没有约束**——UI 层约 30 处 `Duration(milliseconds:)` 字面量（140～460ms 混杂），全仓库没有一处响应系统「减少动画」（`MediaQuery.disableAnimations`）。
3. **横向安全区不镜像**——横屏手机的挖孔/导航条只报在一侧，Pomelo 没有 dsh-Go 的 `MirroredSideInsets` 处理。

另外有两处「规范写了、代码没接上」的双轨：`responsive_kit` 的弹层入口（`showAdaptiveModal` 等）和 `AdaptiveInsets.bottom` 在 `lib/` 中**零引用**，应用层仍用自己的 `showAppModal` / `showRightPanel` / `pageBottomPadding`。建议这次一并收敛。

---

## 1. 逐项详细对比（基于源码）

### 1.1 判定输入：宽 + 高 + 内容 + 偏好

| | dsh-Go（`adaptive_layout.dart`） | Pomelo（`packages/responsive_kit`） |
|---|---|---|
| 输入 | `Size window`、`EdgeInsets padding`、`hasSession`、`sidebarOpen`、`panelOpen` | `width`、`shortestSide`、`platform`、`isTv` |
| 高度规则 | `WindowClass.of(width, height)`：`height < compactHeight(480)` 直接判 `compact` | **无**。`resolveBand(width)` 只看宽度 |
| 输出 | `AdaptiveLayout` 不可变对象：`left(LeftPane)`、`panelWidth`、`panelAvailable`、`panelShown`、`sidebarFits`、`menuAction`、`detail(DetailPresentation)` | `DeviceTier` + `WidthBand` 两个枚举 + `ResponsiveMetrics`（含 `orientation`，但未参与判定） |
| 防抖 | 4dp 网格吸附 + 连续下界判断，避免窗口拖宽时侧栏反复折叠 | 离散断点，无此问题（也无多列求解） |

对 Pomelo 的实际影响（代码可验证）：
- 手机横屏 915×412：`tier = mobile`（`shortestSide` 390，正确），但 `band = md`（840≤915<1200）。按规范 §4，`md` 档意味着「可双栏、内容限宽 960、播放页左右排、页面边距 16」——横向可用高度只剩 ~350，播放页左右排或双栏都会挤。dsh-Go 用 `compactHeight` 正是为了解决这个问题。
- 平板竖屏 768×1024：`band = sm`（正确，单栏 720）。
- 桌面窄窗 500×800：`band = xs`（正确，单栏）。

### 1.2 页面框架与限宽

| | dsh-Go `AppPage`（`page_frame.dart`） | Pomelo `ContentFrame` + 壳层 AppBar |
|---|---|---|
| 限宽 | `contentWidth = 720`，`sideFor(width) = max(inset, (width-720)/2)` | `ContentFrame`：xs 满宽 / sm 720 / md、lg 960 |
| 标题 | 无 AppBar 色块：悬浮玻璃返回键 + 内容区大标题，滚动连续淡出、栏标题连续升起 | 一级页壳层 AppBar；二级页 `Scaffold + AppBar` |
| 使用范围 | 所有二级页统一走 `AppPage` / `AppPage.list` | `ContentFrame` 在 22 个文件使用；但仍有 4 个列表/表单页未套（见 §3.4） |

### 1.3 多列壳层与详情形态

| | dsh-Go | Pomelo |
|---|---|---|
| 壳层 | `AdaptiveScaffold`：`Stack + Positioned` 四列，每列 `_Column` 裁剪 `MediaQuery`（只拿到自己贴边一侧的 inset），`BackdropFrame` 对齐整页背景 | `AdaptiveAppShell`：`Row`（侧栏 + `Expanded` 内容）或 `Stack`（底部浮层） |
| 侧栏 | rail 68 / sidebar 320；桌面可拖拽调宽（默认 284，min 232，max 400，9px 热区，`SharedPreferences` 持久化） | 折叠 76 / 展开 208，按 `band` 切换，不可拖拽、无持久化 |
| 详情 | `DetailPresentation.{page, sheet, panel}` 三态，统一入口 `openAdaptiveDetail(page:, sheet:)`；`sm` 两档高度 sheet（半高/全高，拖拽跟手 + 弹簧 + `rubberBand`），窗口变宽自动转 panel | 独立路由页；宽屏 `ShellDetailScaffold` 保留侧栏；`showRightPanel` 已用于播放队列、评论 |
| 页面状态 | `_Layer` 用 `Offstage + TickerMode + 冻结 MediaQuery` 保留每个 section 的导航栈 | `go_router` 的 `StatefulShellRoute.indexedStack` 内部已是 `Offstage + TickerMode`（已确认 go_router 18.x 源码），无冻结 `MediaQuery` |
| 返回优先级 | `PopScope`：快速面板 > 多选 > 抽屉 | 依赖路由返回 |

### 1.4 弹层

| | dsh-Go | Pomelo |
|---|---|---|
| 实现 | 单一实现 `app_sheet.dart` + `detail_sheet.dart`；普通 sheet 宽 640 居中；`SheetDismissScope` 统一拖拽关闭语义 | **两套**：`lib/shared/widgets/adaptive_dialog.dart`（`showAppModal` / `showAppConfirm` / `showAppCustomDialog` / `showRightPanel`）实际在用；`packages/responsive_kit/lib/src/modals/adaptive_modal.dart`（`showAdaptiveModal` / `Confirm` / `Selection` / `Panel`）只有框架自测引用，`lib/` 零调用 |
| 移动端宽度 | sheet 640 居中（横屏手机也居中在玻璃上） | 底部 sheet 满宽减左右 24 |
| 桌面右侧面板 | `showAdaptivePanel` 按 tier 分流（mobile → sheet） | `showRightPanel` 只处理桌面，调用方自己 `if (tier != mobile)` 分支（`queue_panel.dart`、`track_more.dart`） |

### 1.5 动效

| | dsh-Go（`motion.dart` + `flutter-motion` 技能） | Pomelo |
|---|---|---|
| 令牌 | `AppMotion`：press 90 / quick 160 / standard 240 / collapse 280 / page·push 300 / emphasized 340 / sheetIn 380 / sheetOut 260 / slow 480 / breath 2400；`std / enter / exit / glide` 曲线；四档弹簧 + `settle` + `rubberBand` | 无。UI 层 30 处字面量：140 / 180 / 200 / 220 / 240 / 250 / 280 / 300 / 320 / 360 / 380 / 460 混杂 |
| 减少动画 | `AppMotion.reduced(context)` + `AppMotion.of(context, duration)`（系统关闭时归零）；`AppMotionScope` 灵动档 | **全仓库零引用** `disableAnimations` / `maybeDisableAnimations` |
| 页面转场 | 自定义 `AppPageTransitionsBuilder` + `AppMotion.push` | `theme.dart`：Windows/Linux `FadeUpwards`，Android/iOS/macOS `Zoom` |
| 手势 | 抽屉/面板/详情 sheet 都跟手 + 速度接住落位 | 播放页全屏路由滑入 + 下滑关闭（`player_sheet.dart` 320ms） |

### 1.6 安全区与横屏

dsh-Go `side_insets.dart`：
- `sideInsetFor(padding) = max(left, right)`；`MirroredSideInsets` 在应用根部把左右 inset 镜像成较大的那个，`SideSafeArea` 给内容留边并把横向 inset 清掉。
- 测试 `landscape_geometry_test.dart` 用 4 个窗口（`phoneLeft 915×412 left:36`、`phoneRight left:48 right:36`、`w600 600×900`、`w840`、`w1280`）断言几何值：按键位置、阅读列宽度、sheet 居中、页面标题左边界等。

Pomelo：`pageBottomPadding` 只读 `paddingOf(context).bottom`；`AdaptiveAppShell` 的 AppBar/内容未对横向 inset 做镜像。手机横屏时一侧挖孔只由 `SafeArea` 局部处理，居中内容（播放页、导航胶囊）会偏。

### 1.7 视觉令牌与材质

| | dsh-Go | Pomelo |
|---|---|---|
| 圆角 | `AppShape` 6/10/14/20/28 + pill，全部 `SquircleBorder` | `AppRadius` 8/12/16/26/28，常规圆角 |
| 间距 | 2/4/8/12/16/20/24/32，gutter 16，readingWidth 720 | 4/8/12/16/24/32，page 8，floatingMaxWidth 760 |
| 材质 | `DshSurfaces` 五层（chrome/sheet/card/pill + backdrop），`GlassTier` 区分是否真模糊；hairline 0.5–1px；零 elevation | 玻璃仅限导航胶囊 / 迷你播放胶囊 / 播放页背景；卡片 `surfaceContainerHigh` 分层；`AppElevation.floating` 给瞬态浮层 |
| 主题 | ThemePack 主题包 + 对比度保护 | 6 色 seed + 明暗 |

Pomelo 的令牌约束（`tokens.dart` + `UI_DESIGN.md` + `ui_rules_test.dart`）已经足够，**不需要**为了对齐 dsh-Go 引入 Squircle 或 ThemePack。唯一建议补的是**动效令牌**（见 §2.B）。

### 1.8 测试与守卫

| | dsh-Go | Pomelo |
|---|---|---|
| 布局测试 | `test/landscape/landscape_geometry_test.dart` 等 997 个测试文件，以「几何断言」锁行为（坐标、宽度、居中） | `responsive_kit/test/` 纯函数单测 + `test/architecture/ui_rules_test.dart` 源码文本守卫（12 类规则） |
| 文本守卫 | 只有 `test/arch/import_direction_test.dart` 等少量 | 更完整：裸 MediaQuery、裸弹层、裸 SnackBar、写死底部留白、IconButton tooltip、InkWell cursor 等 |

结论：Pomelo 的文本守卫继续保留并扩充；可借鉴 dsh-Go 的**几何断言测试**，为新增的高度降级与镜像安全区写「窗口几何」测试（见 §3.6）。

---

## 2. 优化方案总览

四条线，按优先级排列：

| 线 | 内容 | 优先级 |
|---|---|---|
| **A. 判定模型补齐** | 高度降级（`compactHeight`）+ 横屏镜像安全区 | P0 |
| **B. 动效约束** | `AppMotion` 令牌 + 减少动画降级 + 页面转场统一 | P0 |
| **C. 双轨收敛与限宽补齐** | 弹层入口收敛到 `responsive_kit`；`ContentFrame` 补齐；规范与代码对齐 | P1 |
| **D. 多栏/桌面增强（可选）** | 纯函数列规划 `resolveColumns` + `AdaptiveScaffold` 原型；桌面侧栏拖拽调宽并持久化；`sm` 两档高度 sheet | P2（先原型后决策） |

---

## 3. 具体改动清单

### 3.1 规范修订：`docs/responsive-ui-spec.md` v3.1 → v3.2

新增/修改条目（同步 `ARCHITECTURE.md` §2.1、`UI_DESIGN.md` §6）：

1. **§1.2 WidthBand 增加高度兜底**：
   - 新增 `compactHeight = 480`（逻辑像素，可配置）。
   - `resolveBand(width, bp, {height})`：`height < compactHeight` → `xs`，否则按宽度落档。
   - 理由：手机横屏时宽度够但可用高度不足；与 `DeviceTier` 不冲突（交互仍按 `mobile`）。
   - 说明：`height` 默认 `double.infinity`，保持现有单测签名兼容。
2. **§1.1 / §9 增加横屏安全区规则**：
   - 应用根部用 `MirroredSideInsets` 把左右系统 inset 镜像为 `max(left, right)`（iOS 横屏惯例），保证居中内容不偏、左右按键对称。
   - 页面层不自行处理横向 cutout；用 `sideInsetOf(context)` 取「每侧应留多少」。
3. **新增 §7.11 动效令牌约束**：
   - 所有显式动画时长/曲线必须来自 `AppMotion`（`lib/shared/ui/motion.dart`）。
   - 分档：press 90 / quick 160 / standard 240 / emphasized 320 / sheetIn 320 / sheetOut 220 / slow 480 / breath 2400；曲线 `standard` / `enter` / `exit` / `glide`。
   - 必须经 `AppMotion.of(context, duration)` 取时长，系统「减少动画」时归零；循环动画用 `AppMotion.reduced(context)` 判断后停在静止帧。
   - 例外：用户可调的风格预设（`NavAnimationStyle` 的 5 档时长）与歌词/进度等数据驱动时长不算动效令牌，保留在各自组件内。
4. **§10 底部留白表述对齐代码**：明确 `pageBottomPadding(context, ref, hasNavigation: ...)` 是宿主层对 `computeBottomInset` 的薄封装（`responsive_kit` 的 `AdaptiveInsets.bottom` 保留给不依赖 Riverpod 的场景），消除「规范要求 A、代码用 B」的歧义。
5. **§11 新增架构测试条目**：
   - 禁止 `AnimationController` / `Animated*` / `transitionDuration` 等动画参数使用裸 `Duration(milliseconds:)` 字面量（白名单：`motion.dart`、`nav_bar_capsule.dart` 的风格预设、`player_sheet.dart` 待迁移项登记后删除）。
   - 禁止在 `lib/` 新增第二套弹层实现（`showAppModal` 等仅允许出现在 `lib/shared/widgets/adaptive_dialog.dart` 与 `selection_sheet.dart` 两个文件，内部委托框架）。
6. **§12 迁移映射更新**：`showRightPanel` → `showAppPanel`（薄封装 `showAdaptivePanel`），`queue_panel.dart` / `track_more.dart` 去掉 `if (tier != mobile)` 分支。

### 3.2 代码改动：`packages/responsive_kit`

| 文件 | 改动 |
|---|---|
| `lib/src/band.dart` | `resolveBand(double width, ResponsiveBreakpoints bp, {double height = double.infinity})`；`ResponsiveBreakpoints` 增加 `compactHeight = 480`（含 `==` / `hashCode` / `toString`） |
| `lib/src/config.dart` | `contentMaxWidth` 不变；`ResponsiveBreakpoints` 构造参数补 `compactHeight` |
| `lib/src/scope.dart` | `resolveCurrentBand` 传 `MediaQuery.sizeOf(context).height` |
| `lib/src/context.dart` | `bandForWidth` 保留（局部 `LayoutBuilder` 无高度时只看宽度）；新增 `bandForSize(Size size)` 走 `resolveBand(width, bp, height: size.height)`；`ResponsiveMetrics` 增加 `height` 字段（可选，便于页面判断 `metrics.height`） |
| 新增 `lib/src/insets/side_insets.dart` | `sideInsetFor(EdgeInsets)`、`sideInsetOf(BuildContext)`、`MirroredSideInsets`、`SideSafeArea`（照 dsh-Go 思路，保留 `DisplayFeature` cutout 可选扩展点） |
| 新增 `lib/src/layout/column_plan.dart`（阶段 D 原型，先不进主干） | `ColumnPlan.resolve(window, padding, ...)` 纯函数，先只做「左侧栏 + 内容 + 右侧面板」三列求解与单测，不接壳层 |
| `test/band_test.dart` | 新增：`height = 479/480` 边界；915×412 → `xs`；1280×800 → `lg`；768×1024 → `sm`；自定义 `compactHeight` |
| `test/side_insets_test.dart` | 新增：左 36 右 0 → 两侧 36；右 36 左 48 → 两侧 48；无 inset → 0 |

**高度降级的语义选择**：统一降为 `xs`（单栏、满宽、播放页上下排），而不是新造一个 band。理由：
- `WidthBand` 四档在规范、网格映射、测试里已固化，新增档位改动面大；
- `xs` 的布局语义（单栏）正好是横屏手机需要的；
- `DeviceTier` 仍为 `mobile`，底部导航胶囊与移动弹层形态不受影响。
- 风险：横屏手机上原本 `band == md` 的「播放页左右排」会变成上下排——这正是期望行为，但需要真机/测试确认播放页在 412 高下上下排不溢出（`player_screen.dart` 的 `LyricScrollView` 需检查）。

**应用侧接入**：
- `lib/app/app.dart` 的 `builder` 在 `AppResponsiveScope` 外再包一层 `MirroredSideInsets`（注意顺序：先镜像再计算 band/tier，避免 `ResponsiveScope` 读到未镜像的 size——`MirroredSideInsets` 只改 padding 不改 size，所以顺序影响小，但放在外层更直观）。
- 检查 `AdaptiveAppShell` 的 AppBar 与底部胶囊在横屏下的左右留白：目前 `floatingSideInset = 12` 相对屏幕边缘，镜像后 `SafeArea` 会同时避开两侧 cutout，需要确认胶囊宽度仍居中。

### 3.3 代码改动：动效令牌 `lib/shared/ui/motion.dart`

新增文件（不塞进 `tokens.dart`，与 `AppToast` / `AppEqualizer` 的「具体控件尺寸单独成组」同理；`tokens.dart` 顶部注释加一行指向它）：

实施时移除未使用的 slow/breath/collapseCurve/glide。

```dart
abstract final class AppMotion {
  static const press = Duration(milliseconds: 90);        // 按压反馈
  static const quick = Duration(milliseconds: 160);       // 淡入淡出、图标切换
  static const standard = Duration(milliseconds: 240);    // 小块展开、列表进出
  static const emphasized = Duration(milliseconds: 320);  // 侧栏/胶囊变形、路由推入
  static const sheetIn = Duration(milliseconds: 320);     // 弹层进
  static const sheetOut = Duration(milliseconds: 220);    // 弹层出（快于进）
  static const standardCurve = Curves.easeOutCubic;

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  static Duration of(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}
```

迁移清单（30 处字面量中，按文件）：
- `lib/shared/widgets/adaptive_dialog.dart:165`（220 → `sheetOut`）
- `lib/shared/layout/adaptive_app_shell.dart:326`（220 → `emphasized` 或 `quick`，侧栏选中动画建议 `quick` 160 或 `standard` 240，统一取值后定）
- `lib/features/playback/presentation/player_sheet.dart:38`（320 → `emphasized`）
- `player_screen.dart:163`（300 → `standard`/`emphasized`）、`:253`（250 → `standard`）
- `player_popovers.dart:39`（140 → `quick`）
- `lyric_scroll_view.dart:118`（360 → `emphasized` 或保留歌词滚动特例）、`:371`（220 → `quick`）
- `desktop_player_layout.dart:230`（250 → `standard`）
- `now_playing_bar.dart:395`（300 → `standard`）
- `cover_image.dart:94`（180 → `quick`）
- `nav_bar_capsule.dart:61-65`：**保留**（用户可调风格预设，登记为例外）
- 其余 `Duration(milliseconds:)` 多为 debounce / 歌词时间偏移 / 轮询间隔，不属动效，不动。

**减少动画降级**：所有 `AnimationController`、`AnimatedContainer`、`AnimatedSwitcher`、`showGeneralDialog` 的 `transitionDuration` 在构造/使用时改为 `AppMotion.of(context, ...)`；循环动画（如播放页旋转封面、加载动画）用 `AppMotion.reduced(context)` 停在静止帧。`player_sheet.dart` 的自定义路由 `transitionDuration` 是 getter 无 context，可在 `buildTransitions` 中读 `MediaQuery.maybeDisableAnimationsOf` 返回 `child` 直通。

**架构测试**（`test/architecture/ui_rules_test.dart` 新增）：
- 扫描 `lib/features/*/presentation` 与 `lib/shared/widgets`、`lib/shared/layout` 中的动画参数行：`duration:\s*(const\s+)?Duration\(milliseconds:`、`transitionDuration:\s*(const\s+)?Duration\(milliseconds:`、`reverseTransitionDuration:`、`AnimatedContainer\(` 邻近的 `duration:`；白名单 `lib/shared/ui/motion.dart`、`lib/shared/layout/nav_bar_capsule.dart`、`lib/shared/settings/nav_animation.dart`（若有）与歌词滚动特例（需登记）。
- 新增规则先加测试再接代码（遵守 AGENTS.md）。

### 3.4 弹层双轨收敛

现状：`lib/shared/widgets/adaptive_dialog.dart` 与 `selection_sheet.dart` 实际在用；`packages/responsive_kit/lib/src/modals/adaptive_modal.dart` 只有框架测试引用。

方案（推荐「框架实现 + 应用薄封装」）：
1. `responsive_kit` 的 `showAdaptiveModal` / `showAdaptiveConfirm` / `showAdaptiveSelection` / `showAdaptivePanel` 补齐 Pomelo 需要的参数与细节：标题字号走宿主注入或由调用方传 `titleStyle`；移动端弹层 padding 走 `AppSpacing`；桌面宽度 `AppLayout.modalWidthDesktop`（由应用封装传参）；`showAdaptivePanel` 的 mobile 分支复用 `showAdaptiveModal`。
2. `lib/shared/widgets/adaptive_dialog.dart` 改为薄封装：`showAppModal` → `showAdaptiveModal(dialogWidth: AppLayout.modalWidthDesktop)`；`showAppConfirm` → `showAdaptiveConfirm`；`showAppCustomDialog` 保留（自定义 builder）；`showRightPanel` → 改名 `showAppPanel` 并委托 `showAdaptivePanel`（旧名保留一个版本，登记在规范 §12）。
3. `queue_panel.dart`、`track_more.dart` 删除 `if (context.tier != DeviceTier.mobile)` 分支，直接调 `showAppPanel`。
4. `selection_sheet.dart` 的 `showSelectionSheet` → 委托 `showAdaptiveSelection`（移动端 `showModalBottomSheet` 保留 drag handle / root navigator 语义，需核对框架实现一致）。
5. 清理：`page_bottom_inset.dart` 注释里「后续可平滑替换为 `AdaptiveInsets.bottom`」的说明改为「`pageBottomPadding` 是宿主封装，`computeBottomInset` 来自框架」，与规范 §10 对齐。

**风险**：`showAppModal` 桌面端用 `SizedBox(width: 480)` 紧约束短路 `IntrinsicWidth`（`AlertDialog` 对滚动视口会抛异常），框架的 `showAdaptiveModal` 已同样处理（`SizedBox(width: dialogWidth, child: _scrollable(body(ctx)))`），但框架的 `_scrollable` 无条件包 `SingleChildScrollView`，而 Pomelo 的 `showAppModal` 依赖调用方自己给滚动容器（如 `QueuePanel` 内有 `ListView`）。收敛时要把「已滚动内容不重复包滚动视口」的策略统一，否则 `ListView` 套 `SingleChildScrollView` 会无限高度报错。建议框架 `showAdaptiveModal` 改为与 Pomelo 一致：不强制包滚动，调用方保证可滚动（或加 `scrollable` 参数，默认 false）。

### 3.5 `ContentFrame` 补齐

已核对：`lib/features` 下 37 个含滚动容器的文件，其中 16 个未引用 `ContentFrame`；逐一看过：
- **应补**（列表/表单页，宽屏需限宽）：`settings/presentation/logs_screen.dart`、`settings/presentation/license_screen.dart`、`dlna/presentation/dlna_screen.dart`（实际实施时确认 `recommend_browse_screen.dart` 是 `SingleChildScrollView` + `CoverGrid` 网格页，按规范不套 `ContentFrame`，故共 3 个）。
- **不补**（网格页铺满 / 弹层 / 播放页 / 组件）：`home_screen.dart`、`cover_grid.dart`、`home_sections.dart`、`recommend_browse_screen.dart`（网格）、`queue_panel.dart`、`lyric_picker_dialog.dart`、`plugin_login_dialog.dart`、`lyric_scroll_view.dart`、`plugin_install_flow.dart`（弹层内）、`sheets_browse_screen.dart`（网格）、`plugin_list_widgets.dart`、`track_more.dart`（弹层/面板内）、`dlna_device_sheet.dart`（弹层内）。
- 已核对 `sheets_browse_screen.dart` 的 `ListView.separated` 仅为网格/列表两态中的列表态渲染容器，整体是网格浏览页，不补。

规范 §4 已写「超宽窗口的列表/表单必须用 `ContentFrame`」，本次把漏的 3 个补上即可；不新增测试（源码文本无法可靠识别「列表页」），在 `UI_DESIGN.md` 新增页面 Checklist 里保持勾选项。

### 3.6 几何测试（借鉴 dsh-Go）

新增 `test/architecture/responsive_geometry_test.dart`（或 `test/layout/`）：
- 用 `tester.view.physicalSize` / `viewPadding` 模拟 4 个窗口：`phoneLeft 915×412 left:36`、`phoneRight 915×412 left:48 right:36`、`tablet 768×1024`、`desktop 1280×800`。
- 断言：
  1. 915×412 下 `context.band == xs`、`context.tier == mobile`；
  2. `MirroredSideInsets` 后 `MediaQuery.paddingOf(context).left == right`；
  3. 宽屏 `ContentFrame` 内容宽度 960、sm 720；
  4. 桌面 `showAppPanel` 面板宽度 420、贴右；移动端同调用出底部 sheet；
  5. 减少动画：`MediaQuery(disableAnimations: true)` 下 `AppMotion.of(context, AppMotion.standard) == Duration.zero`。

### 3.7 阶段 D（可选，先原型后决策）

- **列规划纯函数**：在 `responsive_kit` 新增 `ColumnPlan.resolve(...)`，规则参考 dsh-Go（面板先让位、最小内容宽度、4dp 网格、连续下界防抖），用单测锁定 915×412 / 880×600 / 840 / 1280 边界。先不接壳层；选定试点页（建议曲库或搜索「列表 + 详情」双栏）后再决定是否引入 `AdaptiveScaffold`。
- **桌面侧栏拖拽调宽**：`AppSideNavigation` 右缘加 9px 拖拽热区，宽度范围建议 `min 180 / max 320 / 默认 208`，持久化到 `settings.json`（现有 `settings_store.dart`，不新增依赖）；`band` 仍决定「折叠 76 / 展开」的初始态，用户拖拽只覆盖展开态宽度。
- **`sm` 两档高度 sheet**：只用于非表单面板（播放队列/评论在 `WidthBand.sm` 的移动/平板形态），不涉及输入框 ≤ 3 规则；先评估收益，非必须。
- **不照搬**：抽屉 + rail + sidebar 三态导航、Squircle、ThemePack、自绘桌面标题栏、多 Navigator section 结构（理由见前序分析文档 §6）。

---

## 4. 优先级与验收

| 阶段 | 改动 | 文件 | 验收 |
|---|---|---|---|
| **P0-1** | 高度降级 | `band.dart` / `config.dart` / `scope.dart` / `context.dart` + 单测 + 规范 §1.2 | `flutter test packages/responsive_kit` 全绿；915×412 → xs |
| **P0-2** | 镜像安全区 | 新增 `side_insets.dart` + `app.dart` 根包装 + 单测 + 规范 §1.1/§9 | 横屏左右 inset 相等 |
| **P0-3** | 动效令牌 | 新增 `lib/shared/ui/motion.dart` + 迁移 10 个文件的动画时长 + 减少动画 + 架构测试 + 规范 §7.11 | `ui_rules_test` 新规则通过；`disableAnimations` 下单测归零 |
| **P1-1** | 弹层双轨收敛 | `adaptive_modal.dart` / `adaptive_dialog.dart` / `selection_sheet.dart` / `queue_panel.dart` / `track_more.dart` + 规范 §10/§12 | `lib/` 中 `showModalBottomSheet`/`showDialog` 仅出现在两个封装文件；调用方无 `tier != mobile` 分支 |
| **P1-2** | `ContentFrame` 补齐 | 3 个页面 + `UI_DESIGN.md` checklist | 宽屏日志/许可证/DLNA 页限宽 960 |
| **P1-3** | 几何测试 | 新增 `responsive_geometry_test.dart` | 4 窗口断言全过 |
| **P2** | 列规划原型 / 侧栏拖拽 / 两档 sheet | `responsive_kit/lib/src/layout/`、`adaptive_app_shell.dart` | 先评审原型与单测，再决定是否接入 |

提交前按 AGENTS.md 跑：`flutter analyze`、`flutter test`、`dart format lib test`；`packages/responsive_kit` 单独 `flutter test`。

---

## 5. 三个决策点与实施状态

> 2026-12-21 用户确认：① 接受高度降级落为 `xs`；② 弹层收敛到 `responsive_kit`（框架实现 + 应用薄封装）；③ P2 列规划纯函数原型现在做（不接壳层）。P0 / P1 / P2 原型均已落地，状态如下。

1. **高度降级落为 `xs` 是否接受**（手机横屏播放页从左右排变上下排）。若希望保留播放页左右排，可改为「降级只作用于 `sm/md` 档的页面布局，播放页单独看 `height`」——但那样又多一套规则，不推荐。**→ 已接受并实施**：`ResponsiveBreakpoints.compactHeight = 480`、`resolveBand(width, bp, {height})`、`ResponsiveMetrics.height`、`context.bandForSize(Size)`；单测覆盖 915×412 / 600×900 / 840×700 / 880×600 / 1280×800。
2. **弹层是否收敛到 `responsive_kit`**（推荐），还是反过来删除框架里的弹层 API、以应用层为唯一实现并在规范中登记？前者更符合规范 §2.2「框架零业务依赖、应用薄封装」的原意。**→ 已按推荐方案实施**：框架 `showAdaptiveModal`（`scrollable` 默认 false 不重复包滚动视口；新增 `mobileHeightFactor`）/ `Confirm` / `Selection` / `Panel`；应用层 `showAppModal` / `showAppConfirm` / `showSelectionSheet` / `showAppPanel` 为薄封装（`showRightPanel` 保留一个版本 `@Deprecated` 别名），`showAppCustomDialog` 保留为自定义 builder 封装；`queue_panel.dart` / `track_more.dart` 删除 `tier != mobile` 分支；`page_bottom_inset.dart` 过时注释已清理。
3. **P2 的列规划原型是否现在做**：先做纯函数 + 单测成本低（约 1 个文件），但不接壳层不会立即产生收益；也可以等宽屏双栏有明确产品需求时再做。**→ 已做原型**：`packages/responsive_kit/lib/src/layout/column_plan.dart` 的 `ColumnPlan.resolve` / `ColumnPlanMetrics` + `test/column_plan_test.dart`，未接壳层。

**验证记录**：`packages/responsive_kit` `flutter test` 99 项全过（含新增的减少动画 transitionDuration 归零、`showAdaptiveCustomDialog` mobile/desktop、`showAdaptiveSelection` desktop、`BandBuilder`/`ResponsiveBuilder` 高度降级、`ColumnPlan.singleColumn`、`SideSafeArea` 后代 band 测试）；根仓库 `flutter test` 1164 项全过；根 `flutter analyze` 与 `packages/responsive_kit` `flutter analyze` 均 `No issues found!`；`ui_rules_test` / `layer_rules_test` / `responsive_geometry_test` / `motion_test` 共 37 项全过。

---

## 6. 参考文件索引

dsh-Go（本地解压路径 `/tmp/dsh-go-src/dsh-Go-main/`，未纳入仓库）：
- `app/lib/ui/shell/adaptive/adaptive_layout.dart` — `WindowClass.of` 的 `compactHeight = 480` 与 `AdaptiveLayout.resolve` 列规划
- `app/lib/ui/shell/adaptive/adaptive_scaffold.dart` — `_Column` 裁剪 `MediaQuery`、`columnMedia`
- `app/lib/ui/shell/adaptive/detail_sheet.dart` — 两档高度 sheet、`DetailSheetMetrics`
- `app/lib/ui/shell/adaptive/open_detail.dart` — `openAdaptiveDetail` 三态入口
- `app/lib/ui/shell/page_frame.dart` — `AppPage` 720 限宽与大标题淡出
- `app/lib/ui/common/side_insets.dart` — `MirroredSideInsets` / `SideSafeArea` / `sideInsetFor`
- `app/lib/ui/theme/motion.dart` — `AppMotion` 令牌、`reduced` / `of`、弹簧与 `settle`
- `app/lib/desktop/ui/desktop_layout_state.dart`、`desktop_frame.dart` — 侧栏宽度 232–400、拖拽热区 9px
- `app/test/landscape/landscape_geometry_test.dart` — 4 窗口几何断言测试

Pomelo：
- `docs/responsive-ui-spec.md` — 待修订为 v3.2
- `ARCHITECTURE.md` §2.1、`UI_DESIGN.md` §6 — 同步高度降级 / 动效 / 安全区
- `packages/responsive_kit/lib/src/{band,tier,config,scope,context}.dart`、`modals/adaptive_modal.dart`、`insets/adaptive_insets.dart`
- `lib/shared/ui/tokens.dart`、`lib/shared/ui/page_bottom_inset.dart`
- `lib/shared/widgets/adaptive_dialog.dart`、`selection_sheet.dart`
- `lib/shared/layout/adaptive_app_shell.dart`、`lib/app/app.dart`、`lib/app/theme.dart`
- `test/architecture/ui_rules_test.dart`、`layer_rules_test.dart`
