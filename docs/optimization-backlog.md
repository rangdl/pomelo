# 优化待办（Optimization Backlog）

> 状态：**已完成**（2026-12-10；A1–A10 与 B3、B4 均已落地，A6 的 Windows 原生验证待真机）
> 2026-12-15 更新：B4 听歌统计已实现（与播放历史同源，从 `play_history` 聚合）。
> 来源：对照 [md3Music](https://github.com/zzyoxml/md3Music)（单音源、26 万行的成熟实现）逐项核查 Pomelo 的缺口。
> 用途：按优先级挑活。每条都附代码位置与预估工作量，动手前先读对应章节。
> 关联：[ARCHITECTURE.md](../ARCHITECTURE.md)、[docs/pitfalls.md](pitfalls.md)、[docs/local-library-plan.md](local-library-plan.md)

## 0. 结论摘要

Pomelo 的**架构领先**（插件化多音源、自研音频代理、分层由测试守护），
md3Music 的价值不在架构，而在**功能密度**与**大量真实踩坑后的工程细节**。

因此本文分两类：

- **A 类：缺陷与可靠性**——现有功能没做对，用户每天都会碰到。
- **B 类：能力空白**——Pomelo 完全没有的功能，按产品定位取舍。

> **不要**因为「架构更先进」就认为不需要补功能。4.3 万行 vs 26.3 万行，
> 差的是肉，不是骨架。

---

## A 类：缺陷与可靠性

### A1. `completed` 事件缺守卫（P0）— ✅ 已完成

**原问题**：`lib/features/playback/data/audio_player_service.dart` 收到
`completed` 直接回调，没有「是否真的播完」的判断。

**为什么是真问题**：media_kit 用 mpv 的 `eof-reached` 属性判定完成
（`media_kit-1.2.6/lib/src/player/native/player/real.dart:1943-1956`，且开了
`keep-open=yes`）。音源 CDN 把流提前截断（HTTP 200 但内容不完整）时，mpv
同样认为 EOF 到达，**无法与正常播完区分**。现象是「歌没放完直接跳下一首」，
且不触发换链重试。

**已实现**：

| 产出 | 位置 |
|---|---|
| `PlaybackCompleted` 事实快照（位置 / 时长 / 是否兜底 / 已播比例 / `looksTruncated`） | `lib/features/playback/data/audio_player_service.dart` |
| `kTruncatedPlayRatio = 0.8` 阈值 | 同上 |
| 「最后一次推进中的位置」缓存（mpv 在 completed 时可能已清零实时位置） | 同上 `_lastProgressPosition` |
| 完成回调改为携带快照：`void Function(PlaybackCompleted)` | 同上 |
| 截断判定与失败恢复分流 | `player_actions.dart` `_onPlaybackCompleted` |

**关键设计取舍**：

1. **不能直接读实时位置**。mpv 在 `completed` 时 `time-pos` 可能已被清零，
   直接读会得到 0，把正常播完误判成截断。所以缓存「最后一次推进中的位置」
   （仅在 `playing` 时更新），事件路径用它。
2. **时长未知时一律当作正常播完**。没有依据就不要拦——误伤正常播放的代价
   比漏判更高（与 [pitfalls.md](pitfalls.md) §15 的取舍一致）。
3. **`onCompleted` 旧接口保留**，内部转成新签名，避免影响既有调用点。

**测试**：`test/playback/playback_completed_test.dart`（9 条）

**工作量**：0.5 天（实际）

---

### A2. 缺位置兜底切歌（P0）— ✅ 已完成

**原问题**：只依赖 `completed` 事件。media_kit 在 Windows / seek 边界偶发
不触发，表现为「播完不自动续播」。

**已实现**：新增纯逻辑类
`lib/features/playback/domain/playback_progress_gate.dart`（`PlaybackProgressGate`），
承担两件事：

| 能力 | 说明 |
|---|---|
| 位置兜底完成 | `playing && position >= duration - 500ms` 且本曲未触发过 → 补一次完成 |
| 装载期回退抑制 | `open()` 后位置从 0 重新计数、刷新链接后尚未 seek 到位时，丢弃小于目标的采样 |

**关键设计取舍**：

1. **兜底留 500ms 容差**：mpv 最后一次 `time-pos` 常停在 `duration - 几毫秒`，
   严格相等会永远等不到。
2. **每曲只触发一次**：`_completionFired` 防重入，`beginTrack()` 换曲复位。
3. **引擎已报 completed 时兜底让路**：避免两条路径同时触发。
4. **回退抑制有 12s 超时**：seek 失败时宁可让进度条闪一下，也不能让位置永久冻结。
5. **暂停在曲尾不触发**：用户手动停在结尾不该自动切歌。

**接线点**：

- `audio_player_service.dart` 的位置监听里调用 `shouldFireCompletion`
- `refreshCurrent()` 在 `open()` **之前**调用 `expectSeekTo(position)`，
  覆盖「open 归零 → seek 回原位」的中间窗口
- `seek()` 自身也开启抑制（用户拖到中后段时的定位窗口）

**测试**：`test/playback/playback_progress_gate_test.dart`（17 条）

**验证**：`flutter analyze` 无问题；`flutter test` 547 条全通过。

**工作量**：0.5 天（实际）

---

### A3. 播放失败处理过于粗糙（P0）— ✅ 已完成

**现状**：`lib/features/playback/application/player_actions.dart:717-758`
固定 5 秒后跳下一首，不区分失败类型，也不感知网络状态
（Pomelo **没有** `connectivity_plus` 依赖）。

**参考做法**（md3Music）：

| 机制 | 位置 |
|---|---|
| 失败分类 `{networkUnavailable, transientResolution, authRequired, paidContent, userCanceled}` | `playback_recovery_budget.dart:58-75` |
| 只有瞬时类静默自愈，鉴权/付费保留常驻错误提示 | `player_provider.dart:1117-1144` |
| 双档退避预算：前台 1/2/4/8s，后台 30/60/120s | `player_provider.dart:1508-1526` |
| 断网只 toast 一次，等网络恢复事件自动续播 | `player_provider.dart:1148-1166` |
| 单飞 token 防重试风暴 | `playback_recovery_flight.dart` |

**已实现**：

| 产出 | 位置 |
|---|---|
| `PlaybackFailureKind` + `PlaybackRecoveryBudget`（双档退避） | `features/playback/domain/playback_recovery.dart` |
| 失败分类：错误码优先，其次按异常文本猜 | 同上 `classifyPlaybackFailure` |
| `networkStatusProvider` / `networkRecoveredProvider` | `shared/network/network_status.dart` |
| 前后台状态 `playbackForegroundProvider` | `playback_providers.dart` |
| 分流：断网等待 / 瞬时退避自愈 / 鉴权付费常驻提示 | `player_actions.dart` `_reportPlayFailure` |
| 成功即复位（4 个成功出口统一走 `_onPlaybackSucceeded`） | 同上 |

**关键设计取舍**：

1. **断网不消耗重试预算**。等两小时网络恢复也该能播；用次数推进（而非
   已等待时长）保证前后台切换不跳级。
2. **单飞 token 用对象身份**，而不是比较 `item.id`：用户手动重播同一首时，
   旧定时器必须失效，否则会跳掉新的一次播放。
3. **失败分类认不出来时按瞬时失败**。宁可多试一次，也不要因为归类失败
   直接跳过一首本来能放的歌。
4. **`connectivity_plus` 只表示「有没有网络接口」**，连上 Wi-Fi 但无外网
   仍报 online。所以它只用于「断网时别重试」，不用于「在线一定成功」。

**测试**：`test/playback/playback_recovery_test.dart`（13 条）

**实际工作量**：2 天（含测试）

---

### A4. 音质只有「请求」，没有「失败后逐档降级」（P0）— ✅ 已完成

**现状**：`lib/features/playback/application/source_resolver.dart:340` 的
`resolveWith` 只调用一次 `getMediaSource`，失败就换插件兜底。

**基础设施已有**：
- `lib/shared/models/track_source.dart:144-154` 的 `qualityFallbackOrder(preferred)`
- `TrackVariant.available` 已建模，`pickVariant` 已按可用档位挑选

**缺的只是「取链失败后降档重试」这个循环。**

**关键经验**（md3Music `kugou_api_client.dart:1374-1437`）：上游在请求音质不可用
时**常常静默返回更低音质**，「拿到链接」不等于「拿到请求的音质」。必须核对
插件回填的 `quality` 字段，不一致就继续降档。

**已实现**：

| 产出 | 位置 |
|---|---|
| `QualityDowngradePlan`（降级链 + 插件写法换算 + 实际音质判定） | `features/playback/domain/quality_downgrade.dart` |
| `resolveWith` 改为逐档循环，档位失败/静默降质都继续降 | `source_resolver.dart` |
| 日志加 `actualQuality` 字段，便于回看「到底给了什么」 | 同上 |

**关键设计取舍**：

1. **插件没回填 `quality` 时接受**。多数 MusicFree / LX 插件不声明实际音质，
   坚持校验会让这三档白白多请求三次。
2. **拿到比请求更高的档位也接受**，不惩罚。
3. **拿到不在降级链里的档位**（如统一表里没有的值）无从比较，接受——
   否则会无限降级。
4. **降到最低仍只有低档时返回低档**：有声音比没声音重要，日志里能看出
   实际档位。

**测试**：`test/playback/quality_downgrade_test.dart`（13 条）

**实际工作量**：1 天

---

### A5. 兜底链没有总预算（P0）— ✅ 已完成（B 方案）

**现状**：`lib/features/plugins/runtime/pomelo_plugin_runtime.dart:466,479`
单插件 `getMediaSource` 超时 45s。跨插件兜底是串行循环
（`source_resolver.dart:200-250`），最坏情况 45s × N，用户可能等数分钟。

**参考做法**（md3Music `kugou_api_client.dart:1374+`）：`getSongUrlWithFallback`
有 `totalTimeout = 45s` 覆盖整条降级链。

**已实现（B 方案：每轮迭代前检查 deadline）**：

| 产出 | 位置 |
|---|---|
| `ResolveBudget` / `ResolveBudgetExhausted` | `features/playback/domain/resolve_budget.dart` |
| `resolve()` 在两处循环开头检查预算（来源循环 + 兜底插件循环） | `source_resolver.dart` |
| 总预算 `resolveTotalBudget = 60s` | 同上 |
| 耗尽时抛可识别的 `StateError`（文案说明等了多少秒） | 同上 |

**为什么不选 A 方案（给单次调用加 deadline）**：超时不会真正取消 isolate
里的调用，只会在宿主侧留一个僵尸 Future；而多穿一层 deadline 要改插件运行时
的调用协议，收益有限。

**测试**：`test/playback/resolve_budget_test.dart`（6 条）

**实际工作量**：0.5 天

---

### A6. Windows 媒体控制完全没生效（P0）— ✅ 已实现（vendor 方案；原生验证待 Windows 主机）

**现状**（已核实）：

| 事实 | 位置 |
|---|---|
| `audio_service 0.18.19` 的 `platforms` 只有 android / ios / macos / web | 包 pubspec |
| `windows/runner/` 是 Flutter 默认模板，无任何 `MethodChannel` | — |
| `playbackState` 在 Dart 侧只有写入、没有读取者 | `audio_player_service.dart` |

**影响**：Windows 上媒体键（播放/暂停/上一首/下一首）、系统播放控制中心、
任务栏媒体卡片**全部无效**。`AudioPlayerService extends BaseAudioHandler`
的代码在 Windows 上只是空转。

**参考做法**（md3Music 全部自写 Win32 runner）：

| 能力 | 实现要点 |
|---|---|
| AUMID | `SetCurrentProcessExplicitAppUserModelID` 必须在建窗前；便携版还要运行时补建带 AUMID 的开始菜单 .lnk |
| SMTC | `ISystemMediaTransportControlsInterop::GetForWindow` 绑 HWND |
| 时间轴 | **必须走 `UpdateTimelineProperties`**，不能每秒全量 `UpdateMetadata`，否则封面每秒闪一次 |
| 任务栏按钮 | 等 `TaskbarButtonCreated` 消息到了才加；`WM_COMMAND` 要在交给引擎前吃掉 |
| 单实例 | `Local\` 互斥体（不用 `Global\`，需要特权）；激活已有窗口时**不过滤** `IsWindowVisible` |
| 托盘 | `WM_CLOSE` → 隐藏；退出走 `requestQuit` → Dart 收尾 → `finishExit` → `Destroy` |
| 首帧 | DWM cloak 隐藏窗口 → `SetNextFrameCallback` 里 uncloak |

**已实现（vendored `audio_service_win`，不是自写 Win32）**：

| 产出 | 位置 |
|---|---|
| vendored 包（MIT，上游 0.1.0） | `packages/audio_service_win/` |
| 进程 AUMID（必须在建窗前设置） | `windows/runner/main.cpp` 的 `SetCurrentProcessExplicitAppUserModelID` |
| 错误接入日志 + AUMID 常量 | `audio_player_service.dart` `_wireWindowsMediaControls` |

**为什么选 vendor 而不是自写**：上游已经把这套 SMTC 该踩的坑都踩了——
`UpdateTimelineProperties`、状态去重、封面异步 + generation 防串、
`CommandManager().IsEnabled(false)`、Windows N 版降级。自写这几块的成本
远大于读一遍上游。

**本地改动 3 处**（详见 `packages/audio_service_win/README.md`）：

1. `configure` 的 `appId` 缺失时兜底为 `com.pomelo.pomelo`；
2. 新增 `AudioServiceWin.onError`，把失败接进 `AppLogger`；
3. **CMake 不用 `apply_standard_settings`**：它注入的 `_HAS_EXCEPTIONS=0`
   会让插件的 `try/catch`（捕获 `winrt::hresult_error`）编不过。

**验证状态**（2026-12-10 更新）：

- ✅ `flutter analyze` 通过；Dart 侧判定逻辑抽成
  `MediaItemDurationSync` 并有 6 条单测。
- ✅ **Windows 真机已验证**（2026-12-10）：媒体键（播放/暂停/上一首/
  下一首）、系统控制中心、任务栏媒体卡片、封面显示均正常，切换曲目
  封面不闪。
- ⚠️ 真机验证时发现**控制中心进度条不可拖拽**，已修复（见下）。

**真机验证发现的缺陷：进度条不可拖拽**

| 项 | 内容 |
|---|---|
| 现象 | 媒体卡片上进度条可见，但拖动无反应 |
| 根因 | 时间轴端点只认 `MediaItem.duration`。网络音源插件常不提供时长，`MediaItem.duration` 为 null → 系统收到 `EndTime=0` → 可拖范围是 `[0, 0]`。mpv 解析出真实时长后**从未回写** `MediaItem`，只有播放器内部的 `effectiveDuration` 拿到了值 |
| 修复 | 时长事件与 `open()` 成功后各同步一次；判定抽成 `MediaItemDurationSync.shouldApply`，四道闸：引擎时长为 0 不写、无变化不重发（防封面闪烁）、引擎未加载不写、`loadedId` 与 `MediaItem.id` 不符不写（防换曲瞬间把上一首时长钉到新曲目） |
| 位置 | `audio_player_service.dart` `_syncMediaItemDuration`、`domain/media_item_duration_sync.dart` |

**未做**：无（第 2、3 步已完成，见下）。

**第 2、3 步：托盘 + 任务栏（已完成）**

| 产出 | 位置 |
|---|---|
| `WindowFeatures`：托盘图标、右键菜单（显示/退出）、`ITaskbarList3` 进度条 | `windows/runner/window_features.{h,cpp}` |
| `WM_CLOSE` 在「关闭到托盘」开启时只隐藏窗口，不退出进程 | `flutter_window.cpp` |
| Dart 侧 `WindowHost` 接口 + MethodChannel 实现 + 非 Windows 空实现 | `shared/platform/window_host.dart` |
| 缓冲时任务栏显示进度，出声后清除 | `playback_providers.dart` `windowHostSyncProvider` |

**关键取舍**：

1. **放在独立类里，不塞进 `FlutterWindow`**。后者是模板生成的，改动越少
   越容易跟上游 Flutter 模板对齐；`FlutterWindow` 只加一个成员 + 两处调用。
2. **任务栏进度表示缓冲，不表示播放进度**。播放进度会让任务栏每秒重绘一次，
   而且用户看进度条本来就在播放器界面，任务栏重复显示没有意义。
3. **托盘图标复用应用图标资源**，但必须 `LoadImage` 到 `SM_CXSMICON`——
   `LoadIcon` 拿到的大图标塞进托盘会被粗暴缩放、边缘发虚。
4. **退出菜单项要显式 `RemoveTrayIcon`**。不删的话托盘区会留一个死图标，
   直到用户把鼠标移上去系统才发现进程没了。
5. **非 Windows 平台返回空实现**，调用方不需要判断平台。

**⚠️ 未验证**：这部分是纯 Win32 代码，Linux 环境下无法编译，更无法运行。
只有 CI 的 Windows 构建能证明「能编过」，托盘与任务栏的实际行为
（图标显隐、右键菜单、关闭到托盘、进度条）**完全没在真机上试过**。

---

### A7. 日志无脱敏（P1，涉及隐私）— ✅ 已完成

**现状**：`lib/shared/logging/app_logger.dart` 有 4MB 上限 + 滚动，但**没有脱敏**。

**实际写入的敏感信息**：
- `source_resolver.dart:131` 与 `:229` 记录**完整播放地址**（含签名/时效参数）
- `media_link_cache.dart:138` 也写完整 URL

这些日志会通过「设置 → 运行日志 → 导出」被 `share_plus` 分享出去。

**参考做法**（md3Music `diagnostic_logger.dart:155`）：每行写入前脱敏——
URL 只保留 scheme + host，其余 `[URI_REDACTED]`；`authorization` / `cookie` /
`token` / `password` / `user_id` 等字段值统一 `[REDACTED]`，导出时再脱敏一次。

**已实现**：

| 产出 | 位置 |
|---|---|
| `sanitizeLogText` / `sanitizeLogLine`（纯函数） | `shared/logging/log_sanitizer.dart` |
| 写盘时脱敏 + 导出时再脱敏一次（幂等） | `app_logger.dart` |
| `sanitize` 开关：`!kDebugMode` | 同上 |

**关键设计取舍**：

1. **Debug 构建关闭**（用户要求）。开发时就是要看完整 URL 排查签名与重定向；
   debug 日志不外发。Release / Profile 一律开启。
2. **先 URL 后键值对**。反过来的话 URL 里的 `token=xxx` 会先被键值规则替换，
   留下半截 URL，反而更难读。
3. **保留 scheme + host + path**，只抹 query / fragment。排查时最需要知道
   「打到哪个域名、哪条路径」。
4. **导出再脱敏一次**：磁盘上可能有旧版本（未脱敏）写下的行。

**测试**：`test/shared/log_sanitizer_test.dart`（16 条）

**实际工作量**：0.5 天

---

### A8. 歌词请求无去重 / 负缓存 / 退避（P1）— ✅ 已完成

**现状**：`lib/features/playback/presentation/playback_providers.dart:502-508`
的 `lyricLinesProvider` 每次切歌都直接调插件。同一首歌来回切会重复请求；
「确认无歌词」也不缓存。

> 注：`ref.watch(nowPlayingProvider)` 让 Riverpod 在切歌时自动丢弃旧结果，
> **没有竞态问题**——缺的只是缓存与去重。

**已实现**：

| 产出 | 位置 |
|---|---|
| `LyricRequestDeduplicator` / `LyricNotFoundCache` / `LyricRetryPolicy` | `features/plugins/domain/lyric_request.dart` |
| `fetchLyric` 接入三层保护 | `features/plugins/application/plugin_content_service.dart` |
| `LyricFetchOutcome`（区分「正常返回空」与「失败」） | 同上 |

**踩到的坑（值得记住）**：

1. `whenComplete(() => _inFlight.remove(key))` 会**死锁**：`Map.remove`
   返回被移除的 Future 本身，`whenComplete` 把它当成「还要再等这个 Future」，
   于是这个 Future 等自己，永不完成。改成 `then(_, onError:)` 清理。
2. `whenComplete` 返回的 Future 没人接，失败时是未处理的异步异常。
3. 必须区分「插件正常返回空」与「最终失败」：只有前者才允许写负缓存，
   否则一次网络抖动会让这首歌本会话再也取不到歌词。用 sealed 结果类型
   而不是 null 表达。

**模块归属**：初版放在 `playback/domain`，但调用方是 `plugins/application`，
会让 plugins 反向依赖 playback。已移到 `features/plugins/domain/`。

**测试**：`test/plugins/lyric_request_test.dart`（14 条）

**实际工作量**：0.5 天

---

### A9. 播放位置每秒整队列写盘（P1）— ✅ 已完成（拆表 + 节流）

**现状（已修正早期描述）**：播放状态**早已在 drift 里**（`snapshots` 表
`kind='playback'`），不是 JSON 文件；只有 `playback_providers.dart` 的
注释还写着旧文件名。真正的问题是：`snapshots.payload` 存的是**整份队列
JSON**，每秒重写一次要序列化 200 首曲目。

**已实现（A 方案：拆表 + 节流）**：

| 产出 | 位置 |
|---|---|
| `PlaybackQueue`（一首一行，`position` 主键） | `library/data/tables.dart` |
| `PlaybackCursors`（单行：索引/位置/时长/模式） | 同上 |
| schema v2 → v3 迁移（只建表，旧行保留） | `library/data/database.dart` |
| `savePlaybackQueue` / `savePlaybackCursor` / `loadPlaybackSnapshot`（含懒迁移与损坏跳过） | `playback/data/playback_store.dart` |
| 位置 5s 节流 + 不重置尾随定时器 | `playback_providers.dart` |
| 队列按内容比较，`jumpTo` 不触发重写 | 同上 `_sameTracks` |

**收益**：位置更新的写入量从「200 首 JSON（约 100–300 KB）+ 200 次序列化」
降到「一行整数（约 40 字节）+ 0 次序列化」，约 3 个数量级。

**关键设计取舍**：

1. **旧 `snapshots` 行保留不删**。回退旧版本 App 时还能读到播放上下文
   （与 `docs/pitfalls.md` §13 的教训一致）。
2. **迁移只建表，不做数据搬迁**。搬迁要解析 Track，而数据库层不该依赖
   插件兼容层。改由 `loadPlaybackSnapshot` 懒迁移：读到旧行就回填新表。
   这样即使旧 `snapshots` 行在库升级之后仍存在，也能被接住。
3. **备份包 JSON 形状完全不变**。`exportPlayback` 用新读法重建同一个对象，
   旧版 `PlaybackSnapshot.toJson()` 形状保持一致；当前备份包要求 format 4，播放快照的导入同样输出该形状。
4. **队列为空时清库**（用户主动清空队列）。

**测试**：`test/playback/playback_store_split_test.dart`（17 条，含迁移、
往返、旧备份兼容、单条损坏跳过、备份形状不变）

**实际工作量**：1 天

---

### A10. release 下 widget 报错显示灰块（P2）— ✅ 已完成

**现状**：没有自定义 `ErrorWidget.builder`。release 下 widget 报错会显示
Flutter 默认的灰块，无法定位。

**已实现**：

| 产出 | 位置 |
|---|---|
| `installErrorWidgetBuilder()`（debug 下直接返回，保留红屏） | `shared/ui/error_placeholder.dart` |
| 占位组件：纯显式样式，不读 Theme/MediaQuery，自带 `Directionality` | 同上 |
| 在 `AppLogger.init()` 之后立刻安装 | `main.dart` |

**关键设计取舍**：

1. **不依赖 Theme / MediaQuery**。`ErrorWidget` 可能在 `MaterialApp` 之上
   （甚至根节点）构建，那时没有 Theme/Directionality，一用就抛第二个异常，
   把真正的错误盖掉。
2. **不显示堆栈**。堆栈对用户没意义，且可能含文件路径。摘要 + 「详情见日志」
   足够定位方向。
3. **不吞异常**。错误本身已由 `FlutterError.onError` 写入日志，这里只渲染
   占位，不重复上报。

**工作量**：1 小时

---

## B 类：能力空白

> 按产品定位取舍。Pomelo 是「插件化在线播放器」，本地库/MV/投屏可能不在范围内，
> 但歌词与音频输出类的能力是播放器核心。

### B1. 歌词能力 — 🟢 偏移、折行、逐字、显示模式、来源切换已完成

| 能力 | Pomelo 现状 | 参考实现 |
|---|---|---|
| 逐字/卡拉 OK 高亮 | ✅ **已实现**（增强 LRC 解析 + 当前行扫光渐变） | md3Music `lyric_sweep_fill.dart` |
| 歌词时间偏移调节 | ✅ **已实现**（±10s，0.1s 步进） | md3Music 设置项 ±10s |
| 罗马音/音译 | ✅ **已实现**（数据 + 解析 + 显示开关） | md3Music `LyricLine.roma` |
| 显示模式切换 | ✅ **已实现**（原词/翻译/音译/译+音，点按轮换、长按选） | EchoMusic `LyricsMode` |
| 歌词来源切换 | ✅ **已实现**（选择歌词弹窗：手动搜索 / 多版本 / 插件切换） | EchoMusic `LyricSourceDialog` |
| 长歌词折行 | ✅ **已实现**（按视觉宽度折行 + 避头尾） | md3Music `lyric_wrap_plan.dart` |
| 长按选歌词复制 | 无 | md3Music `selection/lyric_selection_state.dart` |
| 锁屏/桌面/状态栏歌词 | 仅 iOS 锁屏（`playback_providers.dart`） | md3Music 多通道 |

**已落地（B1-a 偏移 + B1-b 折行）**：

| 产出 | 位置 |
|---|---|
| `LyricOffset` 常量 + `lyricOffsetProvider`（落盘键 `lyricOffsetMs`） | `shared/settings/lyric_offset.dart` |
| 偏移只改查找位置，不改解析出的时间戳 | `lrc_parser.dart` `activeIndex(offset:)` |
| 三处消费点全部接入：播放页、迷你胶囊、iOS 锁屏 | `lyric_scroll_view.dart`、`now_playing_bar.dart`、`lockScreenLyricSyncProvider` |
| `LyricWrapPlan`：按视觉宽度折行（全角 2 / 半角 1）、标点悬挂、优先词边界 | `playback/domain/lyric_wrap_plan.dart` |
| `LyricRowGeometry`：折行后逐行高度累加 + 精确居中 | 同上 |
| 渲染层改用 `itemExtentBuilder`，行高按**该行真实字号**预算 | `lyric_scroll_view.dart` |
| 设置入口：滑杆弹层（201 档，量化到 0.1 秒）+「归零」 | `playback_settings_screen.dart` |

**关键设计取舍**：

1. **偏移用「查找位置偏移」而非「改写时间戳」**。改写时间戳要做全表遍历，
   且偏移归零后不能还原精度；查找时减一个量是 O(1) 且可逆。
   方向必须写成 `position - offset`：用户调「+0.5 秒」的直觉是「歌词延后」，
   写成加法会与文案相反。
2. **折行按视觉宽度而非字符数**。中文占 2 单位、拉丁占 1 单位，按字符数
   算会让中英混排的行宽明显不齐。
3. **标点悬挂**：闭合标点（，。！？）允许超出单行宽度留在行尾。中文排版里
   逗号出现在下一行开头比轻微超宽难看得多。
4. **几何预算必须跟着该行真实字号走**。最初统一按当前行 20sp 预算，
   实测一句 2 视觉行的长句给了 102px 而实际只占 40px，列表出现大片空洞；
   改为按 20sp/15sp 分别预算后降到 68px。
5. **`itemExtentBuilder` 而非 `itemExtent`**。折行后每行高度不同，固定
   `itemExtent` 会把长句压扁或撑破，且滚动定位会随进度越走越偏。

**已落地（B1-c 逐字歌词）**：

| 产出 | 位置 |
|---|---|
| `LyricWord(time, text, duration)` + `LyricLine.words` / `hasWordTiming` | `lrc_parser.dart` |
| 增强 LRC 解析：`<mm:ss.xxx>字`，行内 ≥2 个标签才算逐字 | 同上 |
| `LyricDoc.wordByWord`：与行级 `content` 分开存，逐字失败不影响兜底 | `shared/models/lyric_doc.dart` |
| 适配层识别 `wordByWord` / `wordByWordLrc` 字段，支持 URL 下载 | `plugins/compat/lyric_adapter.dart`、`plugin_content_service.dart` |
| 网易云：eapi `/api/song/lyric/v1` 取 YRC 并转增强 LRC，失败退回 Web 行级接口 | 插件仓 `src/netease/api.ts` |
| 酷狗：并发取 `fmt=krc`（`decode=true` 让服务端解压），转增强 LRC；KRC 为空只返回行级 | 插件仓 `src/kugou/api.ts` |
| PM 契约：`PluginLyric { lyric, translation?, wordByWord? }` | 插件仓 `src/types.ts`、`docs/plugin-format.md` §6.4 |
| 渲染：当前行扫光（`CustomPaint` + 4 停渐变），非当前行仍是纯 `Text` | `lyric_sweep_line.dart` |

**逐字歌词的关键取舍**：

1. **逐字单独开字段**。若把 `<...>` 混进 `lyric`，一处格式错误会让整首歌没歌词；
   分开存则可以静默退回行级，`LyricDoc.isEmpty` 判断也不受影响。
2. **行级 `text` 必须由逐字片段拼接而来**。两者不同源时，折行预算按 `text`
   算、绘制按 `words` 画，长句会错位（md3Music 在 KRC 孤立标签行上踩过这个坑）。
3. **原始格式在插件内转换**。网易云 YRC 的字标签是**绝对时间**，酷狗 KRC 是
   **相对行首偏移**——宿主只认一种增强 LRC，转换放插件里，宿主不为各家格式分支。
4. **酷狗不解压 KRC**。KRC 是 zlib + 异或的二进制，客户端解需要 zlib 能力；
   接口支持 `decode=true` 让服务端直出明文，省掉给 PM 新增原生桥。
5. **逐字只在当前行着色**。非当前行整行都是暗的，字级进度没有意义；
   每帧重建整屏 `Text.rich` 也会拖慢滚动。

**测试**：`test/playback/lrc_parser_test.dart`（逐字 5 条）、
`lyric_wrap_render_test.dart`（逐字 2 条，真实布局）；插件仓
`test/netease.test.mjs`、`test/kugou.test.mjs` 覆盖 YRC/KRC 转换与失败降级。

**显示模式与来源切换（本次落地）**：

| 产出 | 位置 |
|---|---|
| `LyricDisplayIntent`：用户意图（要翻译/要音译）与数据可用性分离 | `shared/settings/lyric_display_intent.dart` |
| `LyricDisplayMode`：原词 / 翻译 / 音译 / 译+音 四档 | 同上 |
| 播放页右上角按钮：点按轮换、长按精确选 | `playback/presentation/lyric_controls.dart` |
| 来源切换：`LyricCandidate` + `listLyricSources` + 手动指定 | `plugins/application/plugin_content_service.dart` |
| `LyricLine.romanization` + `attachSecondary` 统一副歌词对齐 | `playback/data/lrc_parser.dart` |

**关键取舍**：

1. **意图与可用性分离**。只存一个枚举的话，用户在有双语的歌上选了
   「译+音」，切到只有翻译的歌时会失效且看不出原因。分离后自动降级，
   选择表还能标注「本曲无翻译」。
2. **点按轮换而不是弹菜单**。最高频的操作是「关掉机翻」，一次点击就够；
   精确选择放长按。
3. **来源缓存键要带来源 ID**，否则切了来源仍显示上一家的歌词。
4. **手动指定来源不兜底**。用户明确选了这一家，静默换成别的会让人以为
   选择没生效。
5. **副标题行数必须与渲染一致**。显示模式是「原词」时不能把翻译算进折行
   预算，否则每行多出一块空白。

**已落地（歌词版本搜索，对齐 EchoMusic `LyricSourceDialog`）**：

| 产出 | 位置 |
|---|---|
| `LyricCandidate` 宿主模型（id / 歌名 / 歌手 / 时长 / 分数 / 标签 / extra） | `shared/models/lyric_candidate.dart` |
| 插件契约：复用 `search({type:'lyric'})` 与 `getLyric({candidate})`，不新增方法名 | 插件仓 `src/types.ts`、`docs/plugin-format.md` §6.4.1 |
| 酷狗：多候选搜索 + 按 `extra.accesskey` 取指定版本 | 插件仓 `src/kugou/api.ts`（标准版与概念版同步） |
| 宿主：候选归一化、按候选取词、缓存键带候选 id | `plugins/compat/lyric_adapter.dart`、`plugin_content_service.dart` |
| 「选择歌词」弹窗：搜索栏 + 候选列表 + 预览 + 插件切换 | `playback/presentation/lyric_picker_dialog.dart` |

**关键取舍**：

1. **复用现有方法而不是新增**。`search` 加 `type: 'lyric'`、`getLyric` 加
   `candidate?` 参数，老插件零改动，`kPmCapabilities` 也不用动。
2. **候选按 `id` 记，不按对象**。酷狗 accesskey 两次请求之间会变，
   按对象记会导致「刚选的又跳回默认」。
3. **`extra` 是插件私域**。宿主只透传不解读，凭证格式由插件决定。
4. **指定候选不兜底**。取不到就返回空，界面提示「这个版本没取到歌词」；
   静默换一版会让用户以为选择没生效。
5. **预览走真实取词**，不是拿候选标题糊弄——预览与最终应用必须同一份数据。
6. **标签按实测判，不照抄参考项目**。EchoMusic 用 `krctype === 1` 判逐字，
   但酷狗该接口实测 `krctype` 恒为 2，真正的区分是 `content_format`
   （`2` = KRC 带逐字，`1` = 普通 LRC）。

**逐字扫光（对齐 md3Music `lyric_sweep_fill.dart`）**：

原先的逐字实现是「到点变色」——`pos >= word.time ? 亮 : 暗`，一个字啪一下
亮起来，没有过渡。md3Music / Apple Music 用的是**扫光**：一条带羽化的光带
连续扫过整行，字在光带经过时是渐亮的。

| 产出 | 位置 |
|---|---|
| 纯算法：墨迹路径、自适应羽化、4 停渐变 | `playback/domain/lyric_sweep.dart` |
| 渲染：`TextPainter` 量字宽 + `saveLayer` + `BlendMode.modulate` | `playback/presentation/lyric_sweep_line.dart` |
| 逐字时长：解析时用「到下一个字起点的距离」填充 | `lrc_parser.dart` `_parseWords` |

**关键取舍**：

1. **前端按墨迹长度推进，字间空白瞬时跨越**。按宽度推进的话每个空格都会
   让光带「卡一下」。
2. **羽化按字宽 + 时长自适应**：慢字窄（边缘锐利）、快字宽（过渡可见）。
   时长非法时必须退回基线，**绝不返回 0**——返回 0 会让渐变退化成硬边界，
   整行看起来又变回「到点变色」。
3. **逐字时长靠解析时推算**。插件输出的增强 LRC 只带起始时间（KRC 原始
   数据虽有每字时长，但统一转成 `[mm:ss.xxx]` 后丢了）。解析时取「到下一个
   字起点的距离」既兼容现有格式，又不必改插件契约。
4. **不用 `Text.rich` 逐字着色**。逐字着色只能做「整字变色」；扫光需要按字
   的真实宽度算光带位置，所以改用 `CustomPaint`。
5. **像素采样测试不可用**。`RepaintBoundary.toImage` 在无 GPU 的测试环境会
   挂住不返回，改成断言渲染路径 + 纯算法组覆盖渐变数学。

**未做**：长按复制、桌面歌词窗口。

**不要做**：字符栅格化成 `ui.Image`（md3Music 为此写了 4000 行渲染器，
投入产出不成比例）；逐字渐变的 `saveLayer + BlendMode.modulate` 手法也一并
跳过——当前用 `Text.rich` 逐字着色，几十个字重建一次 `TextSpan` 的开销
在真机上可以接受，等有掉帧实测数据再优化。

**剩余**：罗马音（模型 + 解析 1 天）；长按复制与桌面歌词窗口属于交互，
不在 B1 内。

---

### B2. 音频输出能力 — 🟢 响度归一已完成

| 能力 | Pomelo | 说明 |
|---|---|---|
| 均衡器 | **有**（mpv `af` 滤镜，`equalizer_backend.dart`） | — |
| 响度均衡/音量归一 | ✅ **有**（mpv `dynaudnorm`，默认关闭） | 见下 |
| 交叉淡化 / AutoMix | 无 | media_kit 单实例改造成本高，**不建议近期做** |
| 硬件解码探测 | 无 | 平台差异大，收益有限 |
| 输出设备切换 | 无 | Windows 需 WASAPI，Android 需 AudioManager |

**已落地（响度归一）**：

| 产出 | 位置 |
|---|---|
| `LoudnessNormalization` 设置（默认关闭，进一键还原白名单） | `shared/settings/loudness_normalization.dart` |
| `buildAudioFilter(gains, normalizeLoudness:)`：均衡器与响度**共用一条 `af` 链** | `shared/models/equalizer.dart` |
| 关闭均衡器不再直接 `clear()`，改走 `_push`（否则会把响度一起清掉） | `equalizer_controller.dart` |
| 设置页开关，切换后立即下发 | `playback_settings_screen.dart` |

**关键设计取舍**：

1. **用 `dynaudnorm` 而不是按 LUFS 算静态增益**。Pomelo 拿不到曲目响度——
   `Track` 没有该字段，自有插件与 LX 脚本都不返回，音源接口普遍也不提供。
   md3Music 的做法是解码整首歌实测 LUFS，那是另一个量级的工作（它自己也在
   注释里承认「酷狗不返回 volume 字段，只能自己测」）。`dynaudnorm` 实时
   测量、零元数据依赖，代价是轻微压缩感——所以默认关闭。
2. **必须共用 `af` 链**。`af` 是单个字符串属性，谁后写谁生效。两边各自
   `setProperty('af', ...)` 会让用户「开着均衡器打开响度归一，均衡器就没了」。
   所有滤镜链统一由 `buildAudioFilter` 产出。
3. **顺序：均衡器在前、响度在后**。`dynaudnorm` 按输入电平调增益，放后面
   意味着它补偿的是「均衡后」的电平，与用户实际听到的一致。
4. **默认关闭**。它改变原始听感，而大多数用户没被响度跳变困扰——
   默认打开等于替所有人做决定。按发版规则，默认关闭的新开关算 patch。

**测试**：`test/playback/audio_filter_chain_test.dart`（9 条），覆盖
「均衡器全平坦但响度开着」「两者都开」「两者都关」三种组合与 lavfi 桥接。

**未验证**：`dynaudnorm` 是否在当前 media_kit 的 libmpv 构建里可用——单测只
证明字符串拼得对，滤镜能否加载要真机确认。均衡器的 `equalizer` 滤镜有同样的
历史（探测失败会给出明确提示），响度归一目前**没有探测**，加载失败时表现为
「开关开着但没效果」。

---

### B3. 睡眠定时增强— ✅ 已完成

**现状**：`playback_providers.dart:300-328` 只有倒计时型，到点直接 `pause()`。
剩余时间只在重建时计算（`_sleepLabel`），不会自动走字。

**已实现**：

| 产出 | 位置 |
|---|---|
| `SleepTimerMode { countdown, endOfTrack }` | `playback_providers.dart` |
| 等待态 `waitingForTrackEnd` + `consumeEndOfTrackWait()` | 同上 |
| 剩余时间 `ValueNotifier<Duration>`，每秒走字 | 同上 |
| 完成回调里消费等待态（**在切歌之前**） | `player_actions.dart` `_onPlaybackCompleted` |
| UI：两种模式各 5 档 + 关闭；副标题最后 1 分钟显示秒 | `playback_settings_screen.dart` |

**关键设计取舍**：

1. **只在正常播完时消费等待态**。失败/截断不走这条路径——那是异常结束，
   不该被当成「播完了」，否则用户会发现「设了定时但歌被跳走了」。
2. **用独立 `ValueNotifier` 走字**，不走 provider 重建：每秒 `notifyListeners`
   会让整棵播放页重建。
3. **选择项把「多久」与「怎么停」合成一条值**。`showSelectionSheet` 是单一
   值列表，组合后用户点一次就能同时选定，比两步选择少一步。

**实际工作量**：0.5 天

---

### B4. 数据与统计— ✅ 已全部完成（2026-12-15 更新）

| 能力 | Pomelo | 说明 |
|---|---|---|
| 播放历史 | **有**（`play_history` 表，按曲目去重分页每页 30） | 一次播放一行；与收藏分表 |
| 听歌统计 | **有**（从 `play_history` 聚合） | 可选最近 7/30/90/365 天；有效播放判定 |
| 设置一键还原 | **有**（白名单，见下） | — |
| 设置项搜索 | 无 | 约 30 项，**暂不需要** |

**设置一键还原已实现**：

| 产出 | 位置 |
|---|---|
| `resettableSettingsKeys` / `protectedSettingsKeys` / `settingsKeysToReset` | `shared/settings/reset_defaults.dart` |
| 各 Notifier 的 `resetToDefault()`（改内存 + 删盘上键） | `shared/settings/*.dart` |
| `SettingsStore.removeKeys` + `keys` | `shared/settings/settings_store.dart` |
| 编排服务 `SettingsResetService` | `features/settings/application/settings_reset_service.dart` |
| 入口：设置首页 →「还原默认设置」（danger 二次确认） | `settings_screen.dart` |

**关键设计取舍**：

1. **白名单，绝不 `clear()`**。同一个 settings.json 里还有 WebDAV 地址/
   账号/备份范围，一键还原把它们一起清掉，用户只能重新配置。
2. **保护名单优先于白名单**。即使有人误把受保护的键加进白名单，也不会被删。
3. **两件事成对做**：清磁盘键 + 重置内存 Notifier。只清磁盘不重置内存，
   界面仍显示旧值，且下一次 `set()` 会把旧值写回去。
4. **`removeKeys` 复用恢复期间的「待写改动」机制**（用 null 表示删除），
   否则备份恢复期间点还原会因暂停写盘而丢失。

**⚠️ 注意**：`resumeAndReload` 现支持 `null = 删除` 语义，这条路径有
`test/backup/restore_failure_test.dart` 覆盖。

**听歌统计已实现**：`play_history` 一次播放会话一行（`ListeningStatsTracker` 插入后节流更新），
`loadListeningStats(days)` 按所选天数聚合（`playedMs` 累计时长、`validPlay` 计次），统计页提供 7/30/90/365 天切换；
历史列表与统计同源，但展示形态不同（历史按曲目去重分页，统计按天/曲目汇总）。
备份只保留播放记录（`history` section），不单独备份统计。

**工作量**：一键还原 0.5 天；听歌统计 2 天

---

### B5. 桌面端增强（Windows）

| 能力 | Pomelo | 说明 |
|---|---|---|
| 窗口位置/大小持久化 | **已有**（`main.dart:489-530`，300ms 防抖、最大化/最小化/全屏时跳过） | — |
| 媒体键 / 控制中心 | **已有**（`audio_service_win`，2026-12-10 真机验证） | 见 A6 |
| 托盘 / 任务栏 | 代码已完成，**待真机验证** | 见 A6 |
| 单实例 | **已有**（`main.dart` 的 `pomelo.lock` 文件锁） | — |
| 全屏 / 沉浸式播放页 | 无 | `windowManager.setFullScreen(true)` 即可起步 |
| 桌面歌词窗口 | 无 | 依赖 B1 逐字歌词，后置 |
| 便携版自动更新 | 无 | 有发版流程，但无应用内更新 |

**便携版更新的关键设计**（若要做，参考 md3Music）：
可写探测 → 暂存解压 → 核对 exe 版本号 → `ready` 标记 → 等旧 PID 退出 →
`Move-Item` 对 `HResult 5/32/33` 重试 + 回滚 backup → 重启后**比对实际版本**
才报成功。下载侧多镜像 + size + sha256 双校验。

**工作量**：全屏 0.5 天；便携版更新 3-5 天

---

### B6. 工程与 CI

| 能力 | Pomelo | 说明 |
|---|---|---|
| 发版前闸门 | 无 | 检测私有目录/敏感权限/密钥文件存在就终止 |
| 版本号单调兜底 | 无（`bump.sh` 只做 +1） | 以历史最大 `versionCode + 1` 作为水位 |
| 产物名 ASCII 化 | 无 | GitHub 会把中文规范化成 `.` |
| APK 内容断言 | 无 | `aapt2 dump badging` 校验包名/ABI |
| 高频回归清单 | 全量跑 | 按主题精选（播放状态机/本地服务/歌词解析） |
| 竞态类单测 | 少 | md3Music 有 `playback_request_gate` / `spurious_completion_guard` / `position_rewind_gate` 等 |

**测试密度**：Pomelo 1.07 万行 / 4.33 万行 ≈ 1:4；md3Music 14.4 万 / 26.3 万 ≈ 1:1.8。

**建议**：A1-A5 每一条都应配单测，这本身就是在补竞态测试的空白。

---

## C 类：明确不要学

| 反模式 | 为什么 |
|---|---|
| 响应式布局用顶层可变全局变量 | md3Music 的 `navigationRailReservedWidth` / `glassDockSlotHeight` 散落全局，难测难推理。Pomelo 的 `pageBottomPadding` 函数式做法更好 |
| 上帝组件 | `settings_page.dart` 9608 行、`player_provider.dart` 8444 行、`apple_lyrics_view.dart` 7418 行。Pomelo 最大 1548 行，保持住 |
| 字符栅格化成 `ui.Image` | 为逐字性能做到这个程度，复杂度极高 |
| 双份 `LyricPreferences` | 字段高度重复，只为「两种播放页互不污染」 |
| 注释与常量不一致 | `autoReturnMs = 3000` 但注释处处写 5000，且测试用常量而非字面值所以抓不住 |
| 生产代码留 `print()` | 诊断块与 debugPrint 在 release 也会执行字符串拼接 |

---

## D 类：Pomelo 已经领先、别改坏

1. **插件化多音源**：MusicFree / PM / LX 三格式，QuickJS + 独立 Isolate，
   跨插件兜底链 + 熔断器 + 一歌多源（`Track.trackSources`）。
2. **自研 `MediaProxyServer`**：边播边存、Range 缓存、链接缓存、封面并发池（3）、
   TLS 策略、缓存限额、取链进度回报。md3Music **完全没有**音频代理。
3. **分层架构 + `layer_rules_test.dart`** 守护的 6 条硬规则。
4. **无 `shared_preferences`**：天然避开 Windows 上「整文件重写」的坑
   （md3Music 实测偏好文件 1.7MB 时单键写 41-45ms，5 键堵主线程 200ms）。
5. **`JsonFileStore`**：原子写 + `.bak` 回退 + schemaVersion + 单文件写队列。
6. **WebDAV 备份**（md3Music 没有）。
7. **「一次 open」的播放编排**：代理返回虚拟地址，避免「界面切了、耳朵里还在放上一首」。
8. **duck 音量状态机**：不叠乘、用户改动作废记录、只在更低时还原。
9. **窗口位置持久化**：300ms 防抖 + 最大化时跳过保存（`main.dart:489-530`）。

---

## 落地记录

### 第一批（可靠性）— ✅ 全部完成

| 顺序 | 条目 | 状态 |
|---|---|---|
| 1 | A1 + A2 完成守卫 + 位置兜底 | ✅ |
| 2 | A7 日志脱敏（debug 关闭） | ✅ |
| 3 | A9 位置落盘（拆表 + 5s 节流） | ✅ |
| 4 | A10 release 错误占位 | ✅ |

### 第二批（体验）— ✅ 全部完成

| 顺序 | 条目 | 状态 |
|---|---|---|
| 5 | A3 失败分类 + 自愈退避 | ✅ |
| 6 | A4 + A5 音质逐档降级 + 总预算 | ✅ |
| 7 | A8 歌词去重/负缓存/退避 | ✅ |
| 8 | B3 睡眠定时（播完当前曲 + 每秒走字） | ✅ |

### 第三批（能力）

| 顺序 | 条目 | 状态 |
|---|---|---|
| 9 | A6 Windows 媒体控制（vendor） | ✅ 代码完成；2026-12-10 真机验证通过（进度条拖拽缺陷已修） |
| 10 | B4 设置一键还原 | ✅ |
| 11 | B1-a 歌词时间偏移 + B1-b 长歌词折行 | ✅ |
| 12 | B1-c 逐字歌词（含网易云 YRC / 酷狗 KRC） | ✅ |
| 13 | B2 响度归一（`dynaudnorm`） | ✅ |
| 14 | A6 第 2、3 步：托盘 + 任务栏进度条 | ✅ 代码完成，**未真机验证** |
| 15 | B1-d 歌词显示模式切换 + 来源切换 | ✅ |

### 仍未做

| 条目 | 说明 |
|---|---|
| A6 托盘与任务栏 | 代码已完成，**待真机验证**（托盘图标、右键菜单、关闭到托盘、进度条） |
| B1 剩余 | 长按复制；桌面歌词窗口 |
| B2 剩余 | 交叉淡化/AutoMix（不建议近期做）、硬件解码探测、输出设备切换 |
| B4 听歌统计 | ✅ 已实现（`play_history` 聚合，可选 7/30/90/365 天） |
| B5 | 全屏播放页、便携版自动更新 |
| B6 | 发版前闸门、版本号单调兜底等 CI 改进 |

## 附：核查记录

本文所有结论均对照源码核实过，包括：

- Pomelo 侧：`flutter analyze` 通过（`No issues found`）。
- `audio_service 0.18.19` 的 `platforms` 字段（确认不含 Windows）。
- `media_kit-1.2.6` 的 `eof-reached` 判定路径与 `keep-open=yes` 配置。
- 窗口位置持久化**已有实现**，已从早期清单中移除（避免误报）。
- 拖动进度条**不需要**「拖动暂停再恢复」：Pomelo 是 `onChanged` 只更新 UI、
  `onChangeEnd` 才 seek，比 md3Music 更轻。
