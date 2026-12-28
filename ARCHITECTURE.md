# Pomelo 架构与自适应布局设计

> 本文档描述项目的目录结构分层与自适应布局方案。方案的目标是**一次设计、长期稳定**:断点标准采用 Material 3 窗口分级(跨端行业标准),布局决策集中在一层,页面与布局彻底解耦。

## 1. 目录结构

```
lib/
├── main.dart                      # 入口:窗口管理、设置加载、ProviderScope
├── app/                           # 应用级装配
│   ├── app.dart                   # MaterialApp.router + 双主题接线
│   ├── theme.dart                 # 浅色/深色双主题(seed 为主题色,默认蓝,设置页可换)
│   ├── router.dart                # go_router:两级 shell + 全屏子页
│   ├── detail_scaffold.dart       # 二级页外壳(宽屏保留左侧导航)
│   └── player_shortcuts.dart      # 桌面全局快捷键(包在 MaterialApp.builder 外)
├── shared/                        # 跨 feature 的共享层
│   ├── layout/                    # ★ 自适应布局层(核心,见 §2)
│   │   ├── window_class.dart      #   断点定义与测量(M3 标准,永不改)
│   │   └── adaptive_app_shell.dart #   应用外壳:桌面 rail / 移动底栏
│   ├── media/                     #   媒体代理的共享约定(见 §6.3)
│   │   └── media_contract.dart    #   地址判定 + 注入钩子(不依赖 features)
│   ├── settings/
│   │   ├── settings_store.dart    # settings.json 读写(所有设置的持久化底座)
│   │   ├── theme_mode.dart        # 主题模式(系统/浅色/深色)
│   │   ├── theme_color.dart       # 主题色(蓝/橙/绿/紫/粉/青,默认蓝)
│   │   └── audio_quality.dart     # 音质偏好
│   ├── ui/
│   │   └── tokens.dart            #   设计令牌(间距/圆角/字号/图标徽章,见 UI_DESIGN.md)
│   ├── paging/
│   │   └── paged_controller.dart  #   分页状态机(AsyncValue<PagedState>,见 §4.2)
│   ├── models/                    #   ★ 宿主数据模型(与插件格式解耦,见 §6.2)
│   │   ├── track.dart             #     Track(曲目)
│   │   ├── media_item.dart        #     MediaItem 密封类(歌单/专辑/歌手)
│   │   ├── media_source.dart      #     MediaSource(播放地址)
│   │   ├── lyric_doc.dart         #     LyricDoc(歌词 + 译文)
│   │   ├── equalizer.dart         #     均衡器纯数据模型(频段/增益/预设)
│   │   └── comment.dart           #     Comment(评论)
│   └── widgets/                   #   通用组件(SectionHeader/GroupCard/SettingsItem/EmptyState/选择弹层/媒体网格)
└── features/                      # 按功能纵向切分
    ├── home/                      # 首页(搜索 + 播放条)
    ├── search/                    # 搜索(providers + view)
    ├── playback/                  # 播放(domain/application/data/presentation)
    │                              #   application/source_resolver.dart 为取链与兜底(见 §6.4)
    ├── plugins/                   # 插件与 LX 音源(application/data/domain/presentation)
    │                              #   runtime/ 为独立 Isolate 中的 QuickJS 运行时(见 §6)
    │                              #   compat/  为插件↔宿主模型的唯一转换层(见 §6.2)
    │                              #   application/plugin_content_service.dart 为「向插件要内容」(见 §6.4)
    ├── backup/                    # WebDAV 备份(见 §4.1)
    └── settings/                  # 设置页(分组卡片列表)
```

### 各层职责

| 层 | 目录 | 职责 | 是否关心窗口大小 |
|---|---|---|---|
| 装配层 | `app/` | 主题、路由、应用壳接线、跨 feature 组件装配 | 否 |
| **断点层** | `shared/layout/window_class.dart` | 定义并测量窗口分级 | **唯一标准来源** |
| **壳层** | `shared/layout/adaptive_app_shell.dart` | 标题栏 + 导航形态切换 | 是(读断点层) |
| 应用层 | `features/*/application` | 跨页面的业务流程(取链、内容获取、安装) | 否 |
| 数据层 | `features/*/data` | 持久化、网络、原生桥 | 否 |
| 领域层 | `features/*/domain` | 纯数据模型与规则,不依赖 Flutter | 否 |
| 页面层 | `features/*/presentation` | 纯内容,各自管理局部重排 | 只许用 `BandBuilder` / `TierBuilder` / `ResponsiveBuilder`（迁移期允许 `WindowClassBuilder`） |
| 状态层 | `shared/settings`、各 feature 的 providers | 持久化与业务状态 | 否 |

### 1.1 分层约束(由测试守护)

这些规则不是风格偏好,`test/architecture/layer_rules_test.dart` 会在 CI 里
逐条检查。**新增规则先加测试再接代码**,违规会在引入的那次提交被挡下。

| 规则 | 为什么 |
|---|---|
| `shared/` 不得 import `features/` | 底座反向依赖业务,会让任何 feature 都变成「shared 的依赖」,复用通用组件时必须引入整个业务模块 |
| `domain/` 不得 import `presentation/`、`application/` | 业务模型保持纯净;需要状态就下沉到 domain 或抽接口 |
| `data/` 不得 import `presentation/`、`application/` | 持久化与网络不该知道界面流程 |
| 只有 `features/plugins/compat/` 可读写 `Track.raw` | 插件原始条目只允许在兼容层进出,格式一变只影响一处 |
| `features/plugins/runtime/` 不得 import `presentation/` | 插件跑在独立 isolate,不应知道界面层存在 |
| 页面层不得裸比较 `MediaQuery` 尺寸 | 断点只有一个来源(见 §2) |
| 不得使用 `StateProvider` | Riverpod 3 已移除,统一 `NotifierProvider` |

**依赖方向的判断法**:问「这个模块被删掉,谁应该毫不知情」。`shared/` 删掉
任何 feature 都应该照常编译;`plugins` 删掉播放页面也应该照常编译。做不到,
就是方向反了。

**feature 之间允许横向依赖,但要选对入口**:`plugins` 的页面要播放,依赖
`playerActionsProvider` 是正常的(那是「用户点了播放」);`plugins` 的页面要
歌单/专辑/评论,应依赖 `pluginContentServiceProvider`(见 §6.4),不要经由
播放器绕一圈。

## 2. 自适应布局方案

### 2.1 响应式两套体系（见 docs/responsive-ui-spec.md v3.2）

响应式拆成两套**正交**体系，禁止混用：

| 体系 | 取值 | 决定什么 | 典型场景 |
|---|---|---|---|
| `DeviceTier`（设备分级） | `mobile / tablet / desktop / tv` | **交互模型** | 导航形态、弹层形态、热区、tooltip/悬停、焦点、快捷键 |
| `WidthBand`（宽度断点） | `xs / sm / md / lg` | **布局粒度** | 网格列数、内容限宽、单/双栏、侧栏折叠、间距 |

- 宽度阈值默认 `sm=600 / md=840 / lg=1200`，另有高度兜底 `compactHeight=480`（`height < 480` 一律落为 `xs`，解决手机横屏/矮窗口）；集中在 `ResponsiveConfig`（框架包 `packages/responsive_kit`），页面不得写死。
- 横屏安全区在应用根部经 `MirroredSideInsets` 镜像左右 inset 为 `max(left, right)`，页面用 `sideInsetOf(context)` 取留边，不自行处理 cutout。
- 动效统一走 `lib/shared/ui/motion.dart` 的 `AppMotion` 令牌，并经 `AppMotion.of(context, duration)` 响应系统「减少动画」；页面不得写裸动画时长字面量（规范 §7.11，架构测试守卫）。
- `DeviceTier` 判定：`isTv` → 桌面平台 → 移动平台且最短边 ≥ 600 → `tablet` → 其余 `mobile`；未知平台按宽度回退。
- `tv` 为预留档位：所有 `switch` 必须覆盖，具体实现列为后期补充（见规范 §13 阶段 3）。
- 迁移期：现有 `lib/shared/layout/window_class.dart`（`WindowClass` / `WindowClassBuilder` / `CenteredMaxWidth`）逐步迁移到 `packages/responsive_kit`；迁移完成前旧 API 仍可用，新代码按规范使用 `DeviceTier` + `WidthBand`。
- **规则**：布局判断走 `WidthBand`，交互判断走 `DeviceTier`；禁止 `MediaQuery.sizeOf` 裸断点比较或魔法数字。

### 2.2 壳层(唯一做布局决策的地方)

`AdaptiveAppShell`:

- **tablet / desktop**:左侧 `AppSideNavigation` 自定义侧栏(宽度档 sm 折叠 76 / md+lg 展开 208 逻辑像素)+ 内容；导航形态按 `DeviceTier` 决定；`ColumnPlan`（`responsive_kit` 纯函数）是后续宽屏多栏/侧栏拖拽的规划基础，当前尚未接入壳层
- **mobile**:底部玻璃导航栏（玻璃仅限导航胶囊、迷你播放胶囊与播放页背景模糊，见规范 §7.7）
- 标题栏、背景、导航形态全部收敛在这一层

导航形态在断点跨越时切换,`StatefulShellRoute.indexedStack` 保证各分支内容不重建——拖动窗口、旋转屏幕都不丢滚动位置与表单状态。

### 2.3 路由结构

```
StatefulShellRoute.indexedStack        # 一级导航壳(3 个入口)
├── 分支 0: '/'        首页
├── 分支 1: '/library' 我的(收藏 + 最近播放)
└── 分支 2: '/settings' 设置
顶层全屏路由(覆盖壳)
├── '/search'   搜索(可带关键词)
├── '/plugins'  插件管理(自有格式插件 + LX 脚本统一入口,设置页进入)
├── '/toplists' 榜单(可传 extra 榜单项直接进入歌曲列表)
├── '/sheets'   推荐歌单浏览
├── '/sheet'    歌单详情
├── '/album'    专辑详情
└── '/artist'   歌手详情
全屏播放页不走路由,是根 Navigator 上的自定义全屏路由(滑入 + 下滑关闭,见 player_sheet.dart)。
```

### 2.4 页面层规则

1. 页面**不带** Scaffold/AppBar(壳提供);二级全屏页(插件/榜单/歌单/专辑/歌手)自带 `Scaffold + AppBar + 返回`;播放页是全屏自定义路由。
2. 页面内部重排用 `BandBuilder` / `context.band`（布局）与 `TierBuilder` / `context.tier`（交互），不读裸尺寸；迁移期允许 `WindowClassBuilder` / `context.windowClass`。
3. 超宽列表页用 `CenteredMaxWidth` 限行宽。
4. **滚动内容必须避开底部浮层**。迷你播放胶囊与导航胶囊叠在内容之上、不占布局
   高度，页面自己不留白就会把最后一行压住。统一用
   `pageBottomPadding(context, ref, hasNavigation: ...)`
   （`lib/shared/ui/page_bottom_inset.dart`）：一级页面传 `true`，二级页面不传。
   宽屏（medium / expanded）的导航在左侧侧栏、屏幕底部只有播放胶囊，
   该函数内部按窗口分级自动区分，页面不要自己判断断点。
   禁止写死留白常量，`test/architecture/layer_rules_test.dart` 会检查。
5. **弹层统一走宿主薄封装**：`showAppModal` / `showAppCustomDialog` / `showAppConfirm` / `showSelectionSheet` / `showAppPanel`（`lib/shared/widgets/`），内部委托框架 `showAdaptive*`；调用方不再自行判断 `tier != mobile`（规范 §6 / §12）。
6. **轻提示统一走 `TopToast`**（`lib/shared/widgets/top_toast.dart`，渲染基于
   `toastification`）。四个级别 `info` / `success` / `warning` / `error` 显式选择，
   不要用字符串或布尔值拼级别。位置固定在右上角、宽度按内容自适应。
   禁止直接调 `ScaffoldMessenger.showSnackBar`——SnackBar 在底部，会被播放胶囊
   与导航胶囊遮挡。样式与时长约束见 [UI_DESIGN.md](UI_DESIGN.md) §5.9。

## 3. 主题系统

- `ThemeModeOption`(system / light / dark)与 `AppThemeColor`(默认蓝 `#3B82F6`,蓝/橙/绿/紫/粉/青可选)各自 `Notifier` 持有,`settings.json` 持久化(应用支持目录),启动时由 `main()` 注入 `ProviderScope`。
- 双主题同 seed(主题色,`pomeloTheme(brightness, seedColor)`);背景走 iOS 分组列表风格:浅色 `#F2F2F7` / 深色 `#1C1C1E`,卡片为 `cardTheme.color`(浅色纯白 / 深色 `#2C2C2E`),不是 surfaceContainerHigh。
- 玻璃组件(`liquid_glass_widgets`)通过 `LiquidGlassWidgets.wrap(brightnessResolver: Theme.maybeBrightnessOf)` 跟随**应用主题**;目前用于移动端底部导航栏与迷你播放胶囊(`now_playing_bar.dart` 的 `GlassContainer`)。

## 4. 扩展约定

- **加一级页面**:在 `adaptive_app_shell.dart` 的 `_destinations`/`_titles` 加一行 + `router.dart` 加一个 branch。
- **加设置项**:在 `settings_screen.dart` 的对应分组加 `SettingsItem`(共享组件,见 UI_DESIGN.md §5.1),必要时新增分组。
- **加二级全屏页**:顶层加 `GoRoute`,页面自带返回,从设置页 push。**滚动容器记得用
  `pageBottomPadding(context, ref)` 留出底部空间**（漏了会被架构测试拦下）。
- **新页面要自适应**:内容区套 `BandBuilder` / `ResponsiveBuilder` 局部重排,壳不动。

## 4.2 分页列表(`shared/paging/` + `PagedView`)

歌单 / 专辑 / 歌手 / 榜单 / 推荐歌单这类「一页页往回拉」的列表,统一用
`PagedController`(`shared/paging/paged_controller.dart`)+ `PagedView`
(`shared/widgets/paged_view.dart`),**不要在页面里再手写 `_loading` / `_error` 状态机**。

- 状态是 Riverpod 的 `AsyncValue<PagedState<T>>`:首屏的加载/失败由外层
  `AsyncValue` 表达,翻页进度与翻页失败收在成功值的 `PagedState` 里,因此
  追加下一页失败**不会**把已加载的条目退回整页错误。
- `PagedView` 负责首屏加载圈、失败重试、空数据与「加载更多」;
  页面只提供列表布局(`builder`)、空态文案与可选头部。
- 换数据源(切标签/切插件)调用 `PagedController.start()` 重置并丢弃旧请求;
  页面销毁时 `dispose()`,迟到的结果不会再写状态。
- 只有一个页面的「初始化 + 分页」两段流程(推荐歌单),初始化单独用
  `AsyncValue<List<T>>` 表达,成功后再启动分页控制器,不伪造分页。

## 4.1 WebDAV 备份模块(`features/backup/`)

把设置、收藏、历史、插件等用户数据备份到任意 WebDAV（坚果云 / Nextcloud / 群晖 / Alist），支持从远端恢复。

- **分层**：`domain/backup_manifest.dart`（备份包结构与格式版本校验）、`data/backup_archive.dart`（zip 打包/解包）、`data/webdav_client.dart`（自研 WebDAV 客户端）、`data/backup_repository.dart`（按范围打包/全量还原）、`data/library_backup_sections.dart`（库内 section 与 SQLite 的双向转换）、`data/backup_config.dart`（非敏感配置，存 `settings.json` 的 `webdav` 字段）、`data/backup_secrets.dart`（密码走 `flutter_secure_storage`）、`data/backup_service.dart`（WebDAV 编排）、`data/local_backup_service.dart`（本地 zip 导出/恢复编排）、`presentation/backup_settings_screen.dart`（UI，路由 `/settings/backup`）。
- **本地文件导出/恢复**：备份设置页的「导出到本地文件 / 从本地文件恢复」复用同一份范围配置与 `BackupArchive` / `BackupRepository`（含恢复失败回滚），只是不经过网络。桌面端走系统「另存为」/ 打开文件对话框；移动端没有另存为对话框，导出先写临时文件再弹系统分享面板（与日志导出做法一致）。
- **备份包格式**：单个 zip，`manifest.json` 记格式版本与每个文件的 SHA-256；每类数据一个独立文件。`BackupManifest.currentFormat = 4`：zip 清单必须为 format 4，其他版本的 zip 在解码时直接拒绝。非 zip 的旧版单 JSON 包（format 1）仍由 `BackupArchive.decodeLegacyJson` 识别，`BackupService` 恢复时按 `zip 正式名 → zip .tmp → 旧 JSON 正式名 → 旧 JSON .tmp` 兜底；备份成功后尽力清理远端遗留的旧 JSON。
- **备份范围**：设置 / 媒体库 / 收藏 / 播放记录 / 插件 / 播放队列 / 自定义字体。收藏、播放记录、播放队列的 `track_id` 指向媒体库数字 id，配置层 `effectiveSections` / `effectiveRestoreSections` 在勾选这三项时会强制联动 `library`。
- **不引 WebDAV 第三方包**：pub.dev 上的包都强依赖 dio 且不暴露证书回调，与现有原生 `HttpClient` 网络栈和 `tlsPolicy` 不符；自研 `WebDavClient` 实现 PROPFIND / MKCOL / PUT / GET / MOVE / DELETE，MOVE 覆盖返回 409 时先 DELETE 再重试，服务器不支持 MOVE（405/501）时回退为直接 PUT。
- **密码不落明文**：WebDAV 密码只存 `flutter_secure_storage`，`settings.json` 只存地址/用户名/范围（含 `includeCredentials`、`restoreScope`）；导出的备份包也剔除 `webdav` 字段。
- **坚果云限流加固**：`WebDavClient` 内置全局滚动窗口限流（580 次/30 分钟，留余量）、429/5xx 指数退避重试（尊重 `Retry-After`）、MKCOL 目录结果缓存去重（缓存是客户端实例级的，每次备份新建实例，跨操作不共享）。单次备份典型 3 个请求（MKCOL + PUT `.tmp` + MOVE），`MOVE` 409 时再加 DELETE + MOVE；`baseUrl` 带子路径时要逐段建目录，请求数更多；备份成功后异步探测并清理旧版单 JSON 文件。
- **恢复语义是全量**：先二次确认；恢复前把将被覆盖的本地数据（库内 section 汇总成 `backup_restore_tmp/library.json`，字体与插件 KV 目录各自复制到同目录快照）留一份回滚点；**勾选且包内有的范围清空本地对应表后按备份的数字 id 原样写回**，**未勾选的范围清空本地数据**（`settings` 除外，恢复 `settings` 时保留本地 `webdav` 配置；插件范围清空 `plugins` 表，但不主动清空 `plugins/storage` 目录，只覆盖包内出现的 KV 文件；字体清空 `fonts/` 目录）。不做增量、不按 `identity` 匹配。恢复后需重启生效。
- **数据源与运行时一致**：媒体库、收藏、播放记录、插件、播放队列的运行时与备份都走 `library.sqlite` 的同一张表。**不允许**「运行时读文件、备份读库表」——曾经这样导致备份里的插件段永远为空，且换端恢复后插件没有登录态（见 `docs/pitfalls.md` §13）。

## 5. 稳定性原则(为什么这套不会频繁改动)

1. 断点是 M3 行业标准,不是自定参数——没有"调断点"的需求;
2. 布局决策只有壳层一处,页面与布局解耦——页面增删不动布局;
3. 状态保持靠 indexedStack,与视觉无关——重构皮肤不影响交互状态;
4. 主题切换走标准 `ThemeMode`,玻璃只限定在移动底栏——视觉边界清晰。

## 6. 插件运行时(隔离执行)

插件是第三方 JS,必须假设它会死循环、无限递归或卡住 Promise,因此**每个插件独占一个引擎实例**:

- QuickJS 跑在 **C++ 原生大栈线程**(默认 16MB,Windows `CreateThread` 带
  `STACK_SIZE_PARAM_IS_A_RESERVATION`,POSIX `pthread_attr_setstacksize`),
  不再与 Dart isolate 共用栈——见 [docs/quickjs-engine-host.md](docs/quickjs-engine-host.md)。
- 主 isolate 只保留门面 `PomeloPluginRuntime`(`features/plugins/runtime/pomelo_plugin_runtime.dart`),通过 `SendPort` 发送 `{id, method, args}`。
- worker isolate(`plugin_worker.dart` 的 `_WorkerEngine`)只做协议转发与阻塞 FFI `pomelo_invoke`,不再直接执行 JS;同一时刻只处理一个请求,结果以 `{id, ok, data|error}` 回传。
- 主 isolate 侧调用带超时;超时用 `pomelo_interrupt` 打断 JS(不可捕获的 interrupted 错误),再走 dispose 释放原生内存,超时兜底仍会销毁引擎并 `Isolate.kill(immediate)`。
- JS → Dart 的宿主能力(HTTP / 加密 / zlib / 存储)统一走 `call({target, op, args})` / `callAsync(...)` / `push(type, payload)`,由单例**回调服务 isolate**(`runtime/engine/bridge_isolate.dart`)分发;回调服务只做非阻塞 FFI 回复,绝不调用阻塞 invoke(死锁守卫见架构测试)。
- fetch polyfill 依赖 `rootBundle`,只能在主 isolate 读取,启动时作为参数传给 worker。
- 插件实例闲置 10 分钟自动回收(`plugin_providers.dart`),避免用过的插件常驻一份引擎。例外:当前选中的搜索插件常驻,不挂回收计时器。
- 插件内日志走 `push('log', ...)` 单向通道,不占用调用结果。
- PM 插件由 `pm_compat.dart` 注入全局 `pm` 并登记声明,worker 以 `fn(ctx, params)` 调用;声明解析与校验在 `PomeloDefinition`(`features/plugins/domain/plugin_definition.dart`)。
- LX 脚本由兼容层(`lx_compat.dart`)包装成与自有格式同形的 `getMediaSource` 导出,宿主不区分插件出身。

### 6.2 宿主数据模型与兼容层

宿主模型(`lib/shared/models/`)只描述"宿主用来展示的内容",不含任何插件契约字段:

- `Track{id?,title,artists,album,artwork,duration,genre,releaseDate,trackSources}`；
  `id` 是本地媒体库 `tracks.id` 自增主键（插件返回的未入库曲目为 null），
  插件内曲目 id 在 `TrackSource.id` 上；`identity` 是 `TrackSource` 的计算属性
  （`sourceKey:id` 或 `pluginId:id`），不落盘；`raw` 是插件原始条目(不透明,仅兼容层解读)。
  持久化层只搬运不透明字符串，编解码统一走兼容层的 `rawToStorage` / `rawFromStorage`，
  不直接碰 `Track.raw`。
  一首歌可有多条 `TrackSource`，按优先级排列。
- `MediaItem` 是密封类(歌单/专辑/歌手),`MediaSource` 是播放地址,`LyricDoc` 是歌词+译文,`Comment` 是评论。
- **所有插件↔宿主转换只在 `lib/features/plugins/compat/` 完成**:插件返回的 Map 由 `track_adapter.dart`
  等适配器归一成宿主模型;调用插件前再由同一层还原成插件要求的形状。UI、播放、存储等其它代码
  不读写 `raw`,也不感知 `platform`/`codec` 之类的插件契约字段。

### 6.1 插件格式与兼容文档

PM 为自有格式,规范见 [docs/plugin-format.md](docs/plugin-format.md),模板项目在 `packages/pomelo-plugin`。其它平台的兼容实现分别维护在独立文档中,新增平台时在 `docs/compat/` 下增加对应文件:

- MusicFree 插件:[docs/compat/musicfree.md](docs/compat/musicfree.md)
- LX 音源脚本:[docs/compat/lx.md](docs/compat/lx.md)

### 6.3 媒体代理与宿主约定(`shared/media/`)

本地媒体代理(`features/playback/data/media_proxy_server.dart`)负责取流、落盘
缓存与封面下载。设置项(缓存上限、证书策略、清理缓存)却在 `shared/settings/`
与设置页里,而 `shared/` 不能反向依赖播放模块。

解法是把「约定」抽到 `shared/media/media_contract.dart`,实现由 `main.dart`
在启动媒体服务后注入:

- `isRemoteHttpUrl` / `cachedArtworkUrl` / `MediaCacheUsage` — 各处都要用的
  纯工具,不关心代理是谁;
- `artworkUrlRewriter` — 封面地址改写函数;未注入时(单测)原样返回远端地址;
- `MediaRuntimeHooks` — 设置项变更时的回调(缓存上限、证书策略、读占用、
  三种清理)。

这样设置页与封面组件只认识 `shared/media/`,换掉代理实现不需要改它们。
**新增「设置项要立刻作用于媒体服务」的能力时,继续往钩子里加,不要在
`shared/` 里 import 代理类。**

### 6.4 业务流程的拆分边界

两个跨页面的服务,分别回答不同的问题:

| 服务 | 问题 | 位置 |
|---|---|---|
| `SourceResolver` | 「这首歌的播放地址从哪来」 | `features/playback/application/source_resolver.dart` |
| `PluginContentService` | 「向插件要一份内容」 | `features/plugins/application/plugin_content_service.dart` |

`SourceResolver` 管链接缓存、来源插件、条目直链、跨插件兜底与熔断;
`PlayerActions` 管播放编排(队列、自动切歌、失败重试),调用前者取地址。
`PluginContentService` 管歌词、单曲详情、评论、分享导入、歌单/专辑/歌手,
不碰播放器。`PlayerActions` 上保留了同名转发方法,新代码应直接用
`pluginContentServiceProvider`。

**加新能力时的判断**:需要播放器状态 → `PlayerActions`;只需要插件返回
数据 → `PluginContentService`;两者都不需要、只是地址解析 → `SourceResolver`。

### 6.5 播放流程的固定形态(不要改)

点播放只做三步:

```
构造本地代理地址 → 交给 mpv → 结束
```

```dart
// features/playback/application/playback_orchestrator.dart
final url = proxy.registerTrack(cacheKey, item: item, quality: quality);
unawaited(proxy.prefetchAudio(cacheKey));   // 预热，绝不 await
await _openSource(item, ResolvedSource(url));  // 只把地址交给播放目标
```

**取链、兜底、边播边存全部在代理的 HTTP 请求里完成**,播放层不参与。
这条边界一旦被打破,就会出现「界面切成新歌了,播放流程还在等取链」,
以及更糟的「把失败伪装成成功」——历史上这两种都发生过
(见 [docs/pitfalls.md](docs/pitfalls.md) §16)。

几条硬约束:

1. **不许在播放流程里 `await` 取链。** `prefetchAudio` 只能是
   `unawaited(...)`:它只是提前通知代理「这首可能要播」,慢音源不该
   拖住打开动作。
2. **不许在 open 之后加「确认加载」的等待。** 没有
   `openAndVerify` / `waitForDuration` 这类东西。引擎准备好与否由引擎
   自己的状态表达,播放层不轮询、不重开。
3. **取链成败只在代理层判定，播放器不参与。** 代理拿到播放链接并把数据流
   返回给播放器（写入 `.part` 成功或透传首字节已返回）即算取链成功，不等
   「真的出声」；取链失败计数也完全在代理层，播放层不引用
   `notePlaybackFailed` / `notePlaybackSucceeded` 这类 API。
   位置从 0 推进到非零仅用于 UI 阶段与播放统计（`onPlaybackAdvanced`），
   不再用于取链计数。
4. **代理不可用时的直连回退路径**是唯一允许「先取链再 open」的地方——
   它本来就没有代理那一层，取链没法下沉。

前三条由 `test/architecture/layer_rules_test.dart` 守护：播放层与代理对外 API
均不得出现取链成败计数方法，代理源码必须保留自身的取链成功标记。
新增「成功」出口时先问自己：这处代码属于播放还是取链？取链成败不归播放器管。

### 6.6 大文件的拆分原则

超过约 600 行的文件在 code review 里会被问「为什么还没拆」。拆分按职责,
不按行数硬切:

- **能独立的整块流程**先拆(安装流程、登录弹窗、取链、队列面板);
- **共用的小控件**提到 `*_widgets.dart`,但只放真正被两处以上使用的;
- **互相引用的螺旋**(如 `PluginHost` ↔ `playerWorkerMain`)不硬拆,
  拆开只会把循环依赖换个地方;用分区注释与文档代替;
- 拆分后**保持公开符号与导出不变**,避免同一个重构牵扯几十个调用点。
