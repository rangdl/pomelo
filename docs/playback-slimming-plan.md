# 播放流程瘦身方案

> 状态：已实施（静态检查与单测通过；**未做真机/DLNA 设备验证**）。
> 目标：保证播放流程健壮、可扩展（支持本地引擎与 DLNA 渲染器），不保留旧兼容层。
>
> 核心约束见 [ARCHITECTURE.md](../ARCHITECTURE.md) §6.5 与
> [docs/pitfalls.md](pitfalls.md) §16：播放层不 `await` 取链、不在 open 后确认加载、不轮询重开。

## 一、实施前流程与代码量（基线）

### 代码量（实施前）

| 文件 | 行数 |
|---|---:|
| `lib/features/playback/` 合计 | 15320 |
| `data/media_proxy_server.dart` | 2817 |
| `application/player_actions.dart` | 1553 |
| `data/audio_player_service.dart` | 975 |
| `presentation/playback_providers.dart` | 931 |
| `application/source_resolver.dart` | 705 |

### 实施前播放流程

```
UI（40 处 playerActionsProvider 调用）
  └─ PlayerActions.playItem / playFromList / shufflePlay / safePlay / refreshCurrent / switchSource
       ├─ 四条分支各自选地址：本地归档 / 文件源 / 代理 / 直连回退
       ├─ _openSource → AudioPlayerService.open → mpv
       └─ 回调：onPlaybackAdvanced（位置推进→清零失败计数）、onPlaybackCompleted（自动切歌/截断恢复）

mpv GET 本地代理地址
  └─ MediaProxyServer._handle → _serveAudio
       ├─ 文件源 / 本地归档 / 完整缓存 / localOnly 404
       └─ _ensureCacheTask → _runCacheTask（链接缓存→_resolveRemote→trackResolver→下载 .part→续传→finalize→归档）
             └─ 边下边读响应（整段 / Range / 透传）
```

### 主要臃肿位置

| 位置 | 规模 | 问题 |
|---|---|---|
| `media_proxy_server.dart` | 2817 行 | HTTP 路由、token、缓存任务状态机、下载续传、Range 响应、封面代理、缓存清理、文件源、归档、失败计数、日志全在一个类 |
| `_runCacheTask` | 308 行单函数 | 2 层重取链循环 + 3 次续传循环，收尾逻辑重复 |
| `_serveAudio` / `_streamTaskToResponse` / `_servePartRange` | 约 400 行 | “缓存→fallback→404”重复 4 次；两个流式读循环几乎相同 |
| `_AudioCacheTask` | 163 行 | 14 个可变字段，状态靠布尔组合隐式表达 |
| 归档生命周期 | 约 100 行 | 代理↔归档服务双向回调环 |
| `player_actions.dart` | 1553 行 | 搜索、播放、入库、内容转发、队列预取、失败恢复、换源刷新、代理回调混在一个类 |
| `_playItemBody` 四分支 | 约 160 行 | 成功收尾复制四份；`refreshCurrent` 重写同一逻辑且已漂移 |
| `audio_player_service.dart` | 975 行 | media_kit 封装、audio_service、锁屏歌词、音频焦点、进度闸门/完成判定混在一起 |
| `source_resolver.dart` | 705 行 | 同时服务代理与直连路径，文件源/本地归档解析与编排层重复 |

## 二、目标原则

1. **播放器只管播放**：`AudioPlayerService` 不参与取链、取链失败计数、重试决策。
2. **取链成败由代理层独立判定**：代理拿到播放链接并把数据流返回给播放器即算取链成功，不等“真的出声”。
3. **播放目标抽象化**：本地引擎与 DLNA 渲染器都是 `PlaybackTarget` 的实现；队列、切歌、播放模式留在应用层。
4. **代理提供统一标准媒体流**：Range、Content-Length、Content-Type、容器时长统一由代理保证。
5. **唯一成功/失败信号分层**：
   - 取链成功/失败 → 代理层（清零/累计取链失败计数）；
   - 播放完成/截断 → 引擎层 `PlaybackCompleted`；
   - 位置推进 → 仅用于 UI 进度与播放统计，不再用于取链计数。

## 三、目标目录结构

```
lib/features/playback/
  application/
    playback_orchestrator.dart      # 唯一播放入口：play/refresh/switchSource/skip
    playback_session.dart           # token / 代数 / 状态机
    source_plan.dart                # 来源候选与地址构造
    failure_recovery_controller.dart
    queue_controller.dart
    source_resolver.dart            # 只返回候选地址，不做 IO 预检查
  domain/
    playback_target.dart            # 播放目标抽象
    playback_state.dart
    play_queue.dart / play_mode.dart / playback_recovery.dart / ...
  data/
    engine/
      mpv_playback_engine.dart      # media_kit 封装
      local_engine_target.dart      # PlaybackTarget 本地实现
      session_tracker.dart          # 位置/完成判定纯逻辑
      system_media_bridge.dart      # audio_service / 锁屏 / SMTC
      audio_focus_controller.dart
      resume_state_store.dart
    media_proxy/
      media_proxy_server.dart       # 路由 / 生命周期
      track_registry.dart
      audio_cache_task.dart         # 显式状态机
      audio_downloader.dart
      audio_stream_handler.dart
      file_source_proxy.dart
      cover_proxy.dart
      media_cache_manager.dart
      lease_registry.dart
      archive_bridge.dart
      resolve_failure_tracker.dart  # 取链成败完全在代理层
lib/features/dlna/
  domain/    dlna_device.dart / didl_lite.dart / dlna_error.dart
  data/      ssdp_client.dart / device_description.dart / av_transport_client.dart
             rendering_control_client.dart / gena_client.dart / dlna_network.dart
  application/ dlna_discovery_controller.dart / dlna_renderer_target.dart
  presentation/ dlna_screen.dart
```

## 四、分阶段实施

| 阶段 | 内容 | 验收 |
|---|---|---|
| 0 | 补 characterization 测试：代理透传、封面、缓存清理、取链失败计数 | 拆分前行为基线 |
| 1 | 取链失败完全移入代理层；删除播放器计数 API；更新架构测试 | 播放层无取链计数引用；代理测试覆盖成功/失败/阈值停播 |
| 2 | 代理层拆分到 `media_proxy/` | 主文件 < 400 行；`test/proxy` 全绿并补缺失路径 |
| 3 | 编排层收敛：`PlaybackOrchestrator`、`PlaybackSession`、合并 `refreshCurrent` 与 `_playItemBody`、引擎 open 串行化 | `PlayerActions` 删除或薄门面；可注入假代理/假引擎单测 |
| 4 | 引擎层拆分 + `PlaybackTarget` 抽象 | `AudioPlayerService` < 300 行；`LocalEngineTarget` 单测 |
| 5 | DLNA 协议栈（见 [dlna-plan.md](dlna-plan.md)） | 假 UPnP 设备 / XML 夹具单测 |
| 6 | 代理 LAN 监听、投送 URL、响应头、时长统一 | DLNA 设备可拉流播放、seek、暂停/继续、停止 |
| 7 | 平台权限、多网卡、发现 UI、投送面板 | 真机验证 |
| 8 | Resolver/地址构造收敛、providers 拆分与 DI | 无 `.instance` 硬编码；持久化/锁屏同步有单测 |

## 五、取链失败迁入代理层的设计

| 事件 | 代理层判定点 | 动作 |
|---|---|---|
| 取链成功 | `_taskSource` 拿到 URL，且上游响应可读（写入 `.part` 成功或透传首字节已返回） | `ResolveFailureCounter.success()` 清零 |
| 取链失败 | `_doResolveRemote` 返回 null/抛异常、链接过期重取失败、上游拒绝流 | `_noteResolveFailure` 计数，到阈值通过回调通知编排层停播 |

删除：`MediaProxyServer.notePlaybackFailed` / `notePlaybackSucceeded` 及播放层调用；
架构测试移除“清零只走位置推进”规则，改为断言播放层不再引用取链计数 API。

## 六、风险

1. 代理拆分最容易引入竞态：租约、finalize、归档认领时序必须先用测试钉死。
2. 合并 `refreshCurrent` 与 `_playItemBody` 时，`forceRefresh`、`auto`、失败计数语义要逐条对齐。
3. `player.open` 串行化可能改变快速切歌时序，需真机验证。
4. 代理 LAN 暴露：secret 鉴权必须保留，投送结束后关闭 LAN 监听。

## 七、实施后记录

### 代码量对比

| 文件 / 目录 | 实施前 | 实施后 | 说明 |
|---|---:|---:|---|
| `lib/features/playback/` 合计 | 15320 | 18070 | 包含新增的编排/会话/队列/统一输出等拆分文件；单文件明显变小 |
| `data/media_proxy_server.dart` | 2817 | 602 | 路由、字段与公开入口；实现拆到 `media_proxy/` 9 个 `part` 文件（合计 2249 行） |
| `application/player_actions.dart` | 1553 | 228 | 薄门面；播放流程移至 `playback_orchestrator.dart`（1045 行）及控制器 |
| `data/audio_player_service.dart` | 975 | 323 | 引擎封装拆到 `data/engine/`（7 个 `part` 文件） |
| `presentation/playback_providers.dart` | 931 | 980 | 新增统一输出与远端投送 provider |
| `application/source_resolver.dart` | 705 | 708 | 保留候选地址解析，新增 `source_plan.dart`（217 行） |
| `lib/features/dlna/` | 无 | 4369 | 新增 DLNA 协议栈、发现/投送控制器与 UI（14 个文件） |
| `test/dlna/` + `test/playback/` + `test/proxy/` | — | 12963 | 新增协议、编排、统一输出与代理测试 |

> 注：`media_proxy_server.dart` 主文件仍略高于阶段目标 400 行，剩余主要是公开入口、
> 字段声明与 LAN 监听逻辑；`audio_player_service.dart` 为 323 行（目标 300 行内），
> 均为 `part` 拆分后的合理残留。

### 实施后播放流程

```
UI（统一读取 playbackOutputProvider / 调用 playerActionsProvider）
  └─ PlayerActions（薄门面）
       └─ PlaybackOrchestrator.playItem / safePlay / refreshCurrent / skip
            ├─ PlaybackSessionTracker：代次守卫（快速切歌丢弃旧请求）
            ├─ SourcePlanner：本地归档 → 文件源 → 代理登记 → 直连回退
            ├─ 构造地址 → PlaybackTarget.open（本地 LocalEngineTarget / 远端 DlnaRendererTarget）
            └─ 回调：onPlaybackAdvanced（UI 阶段/统计）、onPlaybackCompleted（自动切歌/截断恢复）
                 FailureRecoveryController 负责自愈退避、断网等待与失败跳歌

本地代理（MediaProxyServer + media_proxy/）
  └─ HTTP 路由 → audio_stream_handler / audio_downloader / audio_cache_task（显式状态机）
       ├─ 取链成功：拿到 URL 且上游可读（写入 .part 或透传首字节）→ ResolveFailureCounter.success()
       ├─ 取链失败：resolve 失败 / 链接过期重取失败 / 上游拒绝流 → 计数达阈值通知编排层停播
       └─ 统一响应头（Content-Type / Content-Length / Accept-Ranges / Content-Range）与容器时长探测

DLNA 投送
  └─ DlnaDiscoveryController（SSDP）→ DlnaCastController.cast
       └─ PlaybackOrchestrator.castToRemote
            ├─ 停本地 → proxy.enableLan() → RemoteMediaPlanner 构造 LAN URL
            ├─ RemoteTargetFactory 构造 DlnaRendererTarget → open（SetAVTransportURI + Play）
            ├─ GENA LastChange / 轮询同步状态；completedStream 接自动切歌
            └─ 停止投送 → stopRemoteCast() → disableLan() → ActivePlaybackOutput 切回本地
```

### 关键语义

- **取链失败计数完全在代理层**：`ResolveFailureCounter` 只由代理读写；播放层与播放器不再调用
  `notePlaybackFailed` / `notePlaybackSucceeded`，架构测试断言两者不存在于播放层与代理对外 API。
- **播放器只管播放**：`AudioPlayerService` 实现 `PlaybackHost` / `PlaybackOutput`，不参与取链、
  取链计数与重试决策；位置推进只用于 UI 阶段与播放统计。
- **统一播放输出**：`ActivePlaybackOutput` 在本地输出与远端目标之间切换，流对象保持不变，
  投送/停止投送对 UI 透明。
- **唯一活动目标**：本地引擎与 DLNA 渲染器同一时间只有一个活动；投送失败路径统一关闭 LAN 监听。

### 阶段 8：DI 收敛

- 新增 `MediaLinkStore` 端口（`media_link_cache.dart`），`MediaLinkCache` 实现它；
  代理新增实例字段 `linkCache`，`SourceResolver` / `PlaybackOrchestrator` 接受可注入的
  `linkCache`（未注入时回退全局实例，兼容现有单测）。
- `playback_providers.dart` 新增 `mediaLinkStoreProvider` 与 `mediaProxyServerProvider`；
  `playerActionsProvider` 与 `DlnaCastController` 通过 provider 获取代理与缓存端口，
  `main.dart` 启动装配处注入具体实例。
- 新增测试：`test/proxy/injected_link_store_test.dart`、`test/playback/injected_ports_test.dart`，
  并补充编排器 `refreshCurrent` / `handleLinkExpired` 使用注入端口的断言。
- 遗留：`main.dart` 启动装配处仍写入全局 `MediaLinkCache.instance` /
  `MediaProxyServer.instance`（业务代码已全部走注入/provider）。

### 验证结果

- `flutter analyze lib test`：No issues found。
- `flutter test test/playback test/proxy test/dlna test/architecture`：608 项全部通过。
- 代理缓存收尾竞态修复：
  - 根因：`audio_stream_handler.dart` 在 `acquireReader()` 失败（任务已进入收尾）时只等
    `task.finalized`（下载结束），此时 `.part` 尚未 rename 为 `.audio`，`hasContent` 为
    false，会误判为无缓存并回退上游透传；改为 `await task.archiveDone`（等 rename/删除
    落定）后再决定命中正式缓存还是回退上游。
  - 测试断言时机：客户端按 `Content-Length` 读满即结束响应，服务端 rename 在响应 EOF
    后几毫秒落定。`test/proxy/concurrent_range_cache_test.dart` 与
    `test/proxy/trial_stream_cache_test.dart` 中原来的立即断言/固定等待（200ms、300ms）
    改为轮询等待 `.audio` 归档或 `.part` 清理（上限 2 秒，20ms 间隔），测试语义不变。
  - 修复后 `flutter test test/proxy` 连续 5 次全部通过（每次 91 项）。
- 测试覆盖：取链失败计数（代理）、代理拆分后透传/Range/续传/缓存/封面、编排器本地与远端投送、
  统一输出切换、DLNA 协议栈与投送控制器、架构分层守卫（含 `dlna`）。

### 未验证项

- 未在 Android / iOS / Windows 真机上验证；未使用真实 DLNA 渲染器验证投送、GENA 兼容性与
  多网卡选路。构建/单测通过不等于真机功能验证通过。

