# Pomelo 页面设计约束(UI Design Constraints)

> 面向所有在本项目新增页面 / UI 组件的智能体与开发者。
> 目标风格:以 uzn 1.7.0 截图(豆瓣首页、设置页)为参照的「Material 3 + iOS 分组列表 + 克制玻璃拟态」。
> 布局与断点规则见 [ARCHITECTURE.md](ARCHITECTURE.md) 与 [docs/responsive-ui-spec.md](docs/responsive-ui-spec.md)（响应式 v3.2：`DeviceTier` 管交互、`WidthBand` 管布局；动效令牌见 §0），本文只管视觉。两份文档冲突时以本文为准。
>
> **本文所有数值都有代码对应物,见 §0。改风格 = 改令牌/主题,不改页面。**

## 0. 风格系统的代码结构

| 关注点 | 唯一来源 |
|---|---|
| 间距 / 圆角 / 图标徽章 / 字号 | [tokens.dart](lib/shared/ui/tokens.dart)(`AppSpacing` / `AppRadius` / `AppIconBadge` / `AppText`) |
| 动效时长与曲线 | [motion.dart](lib/shared/ui/motion.dart)(`AppMotion`)：press 90 / quick 160 / standard 240 / emphasized 320 / sheetIn 320 / sheetOut 220；经 `AppMotion.of(context, ...)` 响应「减少动画」 |
| 主题色 seed / 组件主题(AppBar、Card、输入框、TabBar、按钮、弹层…) | [theme.dart](lib/app/theme.dart) + [theme_color.dart](lib/shared/settings/theme_color.dart) |
| 分组列表组件 | [shared/widgets](lib/shared/widgets/widgets.dart)(`SectionHeader` / `GroupCard` / `SettingsItem` / `StepperSettingItem` / `TrackTile` / `EmptyState` / `showSelectionSheet` / `PosterCard` / `mediaGridDelegate`) |
| 断点与壳层 | [shared/layout](lib/shared/layout/window_class.dart) |

## 1. 设计基调

- **底层是 Material 3**(`useMaterial3: true`,seed 主题色),视觉表达偏 iOS:
  浅灰底 + 白色圆角分组卡片(浅色) / 深灰底 + 深色卡片(深色)。
- **分层靠色块,不靠阴影**。卡片 `elevation: 0`(CardTheme 已统一),禁止投影。
- **玻璃拟态全应用只有两处**:移动端底部导航栏、迷你播放胶囊(与底栏同材质,浮在内容上层)。其余页面禁止任何玻璃/模糊组件。
- **克制用色**:交互强调 = `colorScheme.primary`(主题色,默认蓝 `#3B82F6`,
  设置页可在蓝/橙/绿/紫/粉/青间切换);
  语义图标块跟随主题色(`AppIconBadge`);危险操作 = `colorScheme.error`。
  除此之外不得引入新颜色。

## 2. 色彩令牌

| 令牌 | 取值 / 来源 | 用途 |
|---|---|---|
| 主题色 | `AppThemeColor`(默认蓝 `#3B82F6`,设置页可换,持久化) | 强调色;`colorScheme.primary` 直接用该原色(不再被 M3 压暗) |
| 页面背景 | 浅色 `#F2F2F7` / 深色 `#1C1C1E` | 仅 theme.dart 的 scaffoldBackgroundColor |
| 卡片/分组底色 | `colorScheme.surfaceContainerHigh` | GroupCard、浮动卡、输入框填充 |
| 次要文字 | `colorScheme.onSurfaceVariant` | 副标题、组标题、未选中图标 |
| 图标块底色 | `AppIconBadge.background(scheme)`(主题色 12% 透明) | 设置行等语义图标的方块底 |
| 图标块前景 | `AppIconBadge.foreground(scheme)`(主题色) | 图标块内的 glyph |
| 危险操作 | `colorScheme.error` / `errorContainer` | `SettingsItem(danger: true)` |
| 沉浸页覆盖层 | `AppOverlay.scrim` / `AppOverlay.coverShadow` | 播放页背景压暗、封面投影(仅此一处) |
| 瞬态浮层阴影 | `AppElevation.floating` | 弹出菜单、音量/倍速浮层、拖拽代理等(静态卡片 `elevation: 0`) |
| 桌面悬停/按压 | `AppInteraction.hoverOverlay` / `pressedOverlay` | `ThemeData.hoverColor` / `highlightColor` / `splashColor`，桌面端悬停反馈统一来源 |
| 桌面鼠标指针 | `AppInteraction.clickCursor` | 可点击行/卡片/按钮统一 `SystemMouseCursors.click`（桌面端） |
| 开关选中态 | `AppSwitch.on` `#34C759` / `AppSwitch.thumb` 白 | `switchTheme`，固定系统绿不跟主题色（未选中态仍走中性色） |
| 播放页歌词 | `LyricPalette.resolve(歌词颜色设置, scheme)` | 歌词当前行/已唱、未唱、译文/音译；默认跟随主题色，可在播放设置里固定成色板色 |
| 桌面滚动条 | `AppScrollbar.thickness` 6 / `thicknessHover` 8 / `thumb` / `thumbHover` | `scrollbarTheme`；仅 `DeviceTier.desktop` 由 `PomeloScrollBehavior` 挂载 |

规则:
1. 除上表外**禁止手写任何 `Color(0x…)`**;一切表面/文字色走 `Theme.of(context).colorScheme`。
2. 覆盖在图片上的文字/角标(海报遮罩、播放页)允许用 `Colors.white` / `Colors.black54`(见 `PosterCard._Badge`)。
3. 全应用只有一个强调色 `primary`;禁止用 `tertiary` / `secondary` 表达状态(如「有新版本」也用 `primary`)。

## 3. 排版令牌(`AppText`)

| 层级 | 规格 | 用途 |
|---|---|---|
| 页面大标题 | 壳层 AppBar 统一提供,页面不写 | 一级页面标题 |
| 组标题 | `AppText.sectionHeader` 12,`onSurfaceVariant` | `SectionHeader` |
| 行标题 | `AppText.rowTitle` 14,`w600` | `SettingsItem` / `TrackTile` 标题 |
| 网格卡标题 | `AppText.cardTitle` 13,`w600` | `PosterCard` |
| 行副标题 | `AppText.rowSubtitle` 12,`onSurfaceVariant` | `SettingsItem` / `TrackTile` / `CollectionRow` 副标题 |
| 紧凑文字 | `AppText.compact` 12 | 时间、角标、底栏标签(字号下限 12,保证可读性) |
| 弹层/空态标题 | `AppText.heading` 16,`w600` | 底部弹层标题、`EmptyState.title` |
| 详情页头 | `AppText.detailTitle` 18,`w700` | `CollectionHeader`、侧栏品牌字 |
| 播放页大标题 | `AppText.displayTitle` 22,`w700` | 播放页歌名(沉浸页) |
| 歌词 | 20 / 15(激活/未激活) / 13(译文、音译,`AppText.cardTitle`) | 播放页专用,登记为例外 |
| 长文本 | 单行 `maxLines: 1` + `ellipsis` | 所有列表行 |

## 4. 间距与圆角令牌

间距:`AppSpacing` xs4 / sm8 / md12 / lg16 / xl24 / xxl32;页面左右 `AppSpacing.page`(8,桌面端尽量铺满),
列表页整体用 `AppSpacing.pagePadding`,分组间 `SizedBox(height: AppSpacing.xl)`。

圆角:`AppRadius` badge8(图标块 28×28、chip、封面)/ card12(分组卡、输入框、封面)/
floating16(浮动卡)/ glass26(迷你播放胶囊)/ sheet28(弹层顶角)。
底部导航胶囊的外框圆角**随高度自适应**(= 高度/2),与内部选中指示器同心;
高度调大后不再固定 26,否则内外曲率会不一致。

底部浮层宽度:导航胶囊与迷你播放胶囊共用 `AppSpacing.floatingMaxWidth`(760),
两侧留白共用 `AppSpacing.floatingSideInset`,两者必须同宽。

结构尺寸(`AppLayout`):侧栏展开 `sideNavExpanded` 208 / 折叠 `sideNavCollapsed` 76、
桌面弹层 `modalWidthDesktop` 480 / 右侧面板 `panelWidthDesktop` 420、播放页封面 `playerCoverMax` 320、
状态行 `statusLineHeight` 16、内容限宽 `contentMaxWidth` 960 / `contentMaxWidthTablet` 720。
页面不得再写 76/208/400/460/320 等结构数字。

分隔线缩进:`GroupCard.dividerIndent` 必须用令牌——
`AppSpacing.dividerIndentSettings` 46(`SettingsItem`:8 + 28 + 10);
`AppSpacing.dividerIndentTrack` 58(`TrackTile`:8 + 40 + 10)。

## 5. 组件配方

新增 UI 优先套用配方,全部已实现在 `shared/widgets/widgets.dart`,**禁止复制副本**。

### 5.1 分组列表页(设置/表单类页面首选骨架)
```dart
CenteredMaxWidth(
  child: ListView(
    padding: AppSpacing.pagePadding,
    children: [
      const SectionHeader('分组名'),
      GroupCard(children: [
        SettingsItem(icon: ..., title: ..., subtitle: ..., onTap: ...),
        SettingsItem(icon: ..., title: ..., danger: true), // 危险操作
      ]),
      const SizedBox(height: AppSpacing.xl),
      // …下一组
    ],
  ),
)
```

- 数值类设置（音量 / 播放速度 / 歌词偏移 / 连续失败停止）用 `StepperSettingItem`：
  行尾 `[−] 数值 [+]`，点一下一档、长按连续调整，不再弹层拖滑杆/选档位。
- 参照实现:[settings_screen.dart](lib/features/settings/presentation/settings_screen.dart)、
  [playback_settings_screen.dart](lib/features/settings/presentation/playback_settings_screen.dart)。

### 5.2 歌曲列表行(所有歌曲列表的唯一行组件)
```dart
GroupCard(
  dividerIndent: AppSpacing.dividerIndentTrack, // TrackTile(40 封面)专用
  children: [
    for (final (i, item) in songs.indexed)
      TrackTile(item: item, onTap: () => play(songs, i)),
  ],
)
```
- 封面 URL 用 `trackArtwork(item)` 提取(兼容各插件字段:artwork/coverImgUrl/coverImg/cover/picUrl)。
- 歌曲行一律用 `TrackTile`,不要拿 `SettingsItem` 凑;设置类行才用 `SettingsItem`。
- 参照实现:[library_screen.dart](lib/features/plugins/presentation/library_screen.dart)、[toplists_screen.dart](lib/features/plugins/presentation/toplists_screen.dart)。

### 5.3 筛选/标签行(参照 uzn 豆瓣首页)
- 一级分类:`TabBar`(主题已统一:主题色下划线 + 未选中次要色),横向滚动。
- 二级筛选:纯文字横排(标签 + 值),选中值 `primary` + `w600`,无边框无 Chip 容器。
  筛选/开关禁止使用 `ChoiceChip` / `FilterChip`;通行做法是文字行或文字 + `Switch` 行。
- Chip 仅用于标签云/多选展示,样式统一由 `chipTheme` 提供。

### 5.4 媒体网格卡(歌单/专辑/海报)
```dart
WindowClassBuilder(
  builder: (context, windowClass) => GridView.builder(
    padding: AppSpacing.pagePadding,
    gridDelegate: mediaGridDelegate(windowClass), // 3 / 4 / 6 列,禁止写死
    itemBuilder: (context, i) => PosterCard(
      title: ..., subtitle: ..., coverUrl: ...,
      badge: '评分 8.6',       // 可选,压在封面左下
      aspectRatio: 1,          // 音乐 1:1;影视 2:3
      onTap: ...,
    ),
  ),
)
```

### 5.5 浮动卡片(吸附在内容底部的条)
圆角 `AppRadius.floating` + `surfaceContainerHigh` + `InkWell` 整卡可点,
内部 `IconButton(visualDensity: VisualDensity.compact)`。
参照实现:[now_playing_bar.dart](lib/features/playback/presentation/now_playing_bar.dart)。

### 5.6 底部弹层选择器(所有单选场景唯一入口)
```dart
final picked = await showSelectionSheet<T>(
  context: context, title: '…', current: current,
  options: [SelectionOption(value: v, label: '…', icon: …)],
);
```
参照:settings_screen.dart 的 `_pickThemeMode`。

### 5.7 空状态
`EmptyState(icon:, title:, message:, actions: [FilledButton.tonalIcon(...)])`。
参照实现:[home_screen.dart](lib/features/home/presentation/home_screen.dart)。

### 5.8 玻璃底栏(已存在,禁止复刻)
[adaptive_app_shell.dart](lib/shared/layout/adaptive_app_shell.dart) `_GlassBottomNavigation`;
[now_playing_bar.dart](lib/features/playback/presentation/now_playing_bar.dart) `FloatingNowPlaying`.
除这两处外,任何页面不得再使用 `GlassContainer` / `BackdropFilter`。

### 5.9 轻提示(所有「已保存 / 失败」类提示唯一入口)

```dart
TopToast.info('解析中: …');       // 中性过程提示
TopToast.success('已保存');        // 操作成功
TopToast.warning('该名称已被占用'); // 需要留意但不阻断
TopToast.error('保存失败：$e');    // 操作失败
```

- 位置固定在**右上角**,宽度**按内容自适应**(上限 `AppToast.maxWidth` 420),
  短消息是小胶囊、长消息换行,不横贯窗口。
- 停留时长按级别:info/success 3s、warning 4s、error 5s(`AppToast`)。
  鼠标悬停暂停计时,点击立即收起。
- 同一时刻只保留一条:新提示替换旧提示。
- 配色只用 `colorScheme`(错误 = `errorContainer`,其余 = `inverseSurface`),
  不跟随 toastification 自带的蓝/绿/红。
- **禁止**再直接调 `ScaffoldMessenger.showSnackBar`:SnackBar 在底部,会被
  迷你播放胶囊与导航胶囊遮挡。参照实现:
  [top_toast.dart](lib/shared/widgets/top_toast.dart)。

## 6. 布局与自适应(视觉侧)

1. 一级页面**不带** `Scaffold`/`AppBar`;二级全屏页自带 `Scaffold + AppBar + 返回`(路由规则见 ARCHITECTURE.md §2.3)。
2. 局部重排布局用 `BandBuilder` / `context.band`，交互形态用 `TierBuilder` / `context.tier`（迁移期旧 `WindowClassBuilder` / `context.windowClass` 仍可用）；禁止 `MediaQuery` 裸尺寸比较(弹层高度等用 `LayoutBuilder` 约束驱动)。
3. 超宽窗口的列表/表单页:内容套 `CenteredMaxWidth`(默认 960);网格页需要铺满,不要套(或显式传 `double.infinity`)。
4. 网格列数必须经 `mediaGridDelegate(windowClass)`,禁止写死列数。
5. 页面底部预留浮动条/底栏空间:列表 `padding.bottom ≥ AppSpacing.xl`(`pagePadding` 已含)。

## 7. 禁止清单

- 禁止页面自带 AppBar / 重复导航;禁止在 compact 页面内再画底栏。
- 禁止新增玻璃/模糊效果(唯一例外:移动端底栏与迷你播放胶囊)。
- 禁止卡片阴影/elevation;分层只用 `surfaceContainerHigh` 与背景差。
- 禁止手写 `Color(0x…)`(§2 表内除外);禁止发明表外的字号、圆角、间距——需要新值先加进 `tokens.dart` 再登记到本文。
- 禁止用 `tertiary` / `secondary` 作为第二强调色。
- 插件切换入口只放在标题栏左侧(`PluginPickerButton`),页面内不再重复放置。
- 禁止 `MediaQuery` 裸尺寸比较;禁止 `Platform.isIOS ? …` 的视觉分支。
- 禁止在动画参数位置写裸 `Duration(milliseconds:)` 字面量;统一用 `AppMotion` 令牌与 `AppMotion.of(context, ...)`(用户可调风格预设与数据驱动时长除外)。
- 禁止图片拉伸:封面一律 `BoxFit.cover` + 圆角裁剪(直接用 `PosterCard`)。
- 禁止复制 shared/widgets 里的组件副本到 feature 内;要改样式就改共享组件本身。

## 8. 新增页面 Checklist

1. 页面骨架:一级页 = 纯内容 Widget;二级页 = `Scaffold + AppBar`。
2. 列表/表单页先套 §5.1;歌曲列表先套 §5.2;媒体页先套 §5.4;空态用 §5.7;单选用 §5.6。
3. 颜色、字号、圆角、间距逐项对照 §2–§4,全部来自 `tokens.dart` / colorScheme,无表外新值。
4. 自适应：布局列数/单双栏按 `WidthBand`（`BandBuilder`），交互按 `DeviceTier`（`TierBuilder`）；超宽套 `ContentFrame`（迁移期 `CenteredMaxWidth`）。
5. 深浅色双主题自查:图标块、分隔线、遮罩在深色下对比度正常。
6. `flutter analyze` 零 issue 后交付。
