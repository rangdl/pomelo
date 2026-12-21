# 与 lekis-music 的差距清单（重点：本地库数据模型）

> 调研日期：2026-12-18
> 对照对象：<https://github.com/aoxzh/lekis-music>（月兔音乐，v1.3.1，MPL-2.0，Rust 核心 + Flutter UI）
> 用途：按优先级挑活。本文只做差距盘点，不代表要照搬对方实现；**参考其代码须遵守 MPL-2.0 文件级 copyleft**，只借鉴产品思路则无影响。
> 关联：[local-library-plan.md](local-library-plan.md)、[optimization-backlog.md](optimization-backlog.md)、[webdav-backup-plan.md](webdav-backup-plan.md)

## 0. 结论摘要

两边的**核心定位不同**：Pomelo 是在线音源插件驱动的播放器（MusicFree / LX 兼容，QuickJS 独立 Isolate）；lekis-music 是本地 / NAS 无损曲库播放器（Rust 核心，SMB/WebDAV/NFS/SFTP、Navidrome/Jellyfin/Plex）。

但**本地库数据模型这一层，lekis 明显更成熟**：

- Pomelo 现有模型只解决了「在线多音源曲目归并」：`tracks` + `track_sources` + `track_variants` + `track_search_keys` + 收藏/播放记录/队列。
- lekis 的模型是**本地文件/多来源统一库**：`source → file → track` 三级、`track_file` 多来源挂载（含 CUE 分轨区间、音质分）、`artist / album / genre` 规范化拆表、`artwork` 内容哈希去重、歌词多版本、标签覆盖层、跨设备稳定 `uid` + HLC 同步、智能歌单、库健康与重复检测、离线/流缓存、播客与电台。
- Pomelo 的优势在**在线音源插件**和**分层架构守卫**，这两点 lekis 弱或没有；下面的清单只列「lekis 有而 Pomelo 缺 / 弱」的能力，并区分「与本地库模型直接相关」与「产品能力」。

## 1. 本地库数据模型逐项对照

### 1.1 实体粒度：曲目 ↔ 文件 ↔ 来源

| 维度 | Pomelo 现状 | lekis 现状 | 差距判断 |
|---|---|---|---|
| 曲目实体 | `tracks`：title / artists(JSON 数组) / album(字符串) / artwork(URL 字符串) / genre / releaseDate / durationMs | `track`：title / sort_title / title_sort_key(拼音) / artist_line / album_id(外键) / track_no / disc_no / year / duration_ms / mbid_recording / acoustid / replaygain_json / quality_badge / artwork_id(外键) / overlay_json / composer / work / movement | **中**：Pomelo 缺少 track_no/disc_no/year/排序键/拼音/ReplayGain/作曲家作品乐章，专辑只是字符串不是实体 |
| 来源模型 | `track_sources`：pluginId / sourceKey / sourceId / raw(JSON) / matchKind / matchScore / priority | `source`（音源：local/SMB/WebDAV/NFS/SFTP/Navidrome/Jellyfin/Plex/DLNA/plugin）+ `track_file`（track_id ↔ file_id / source_id / external_id / quality_score，主键四元组） | **高**：Pomelo 只有「在线插件来源」，没有本地文件/网络文件系统/媒体服务器来源的统一抽象；没有 `quality_score` 选源分 |
| 文件层 | 无 | `file`：source_id / path(VfsPath) / size / mtime_ms / tag_hash / scan_state / scan_error / audio_json / last_seen_at / fingerprint(Chromaprint)，`UNIQUE(source_id, path)` | **高**：Pomelo 无文件表、无扫描状态、无增量扫描（tag_hash/mtime）、无音频指纹 |
| 音质档位 | `track_variants`：sourcePk / qualityKey / bitrate / sampleRate / bitDepth / format / available | `file.audio_json`(AudioProps：codec/sample_rate/bit_depth/channels/bitrate_kbps) + `track.quality_badge` 冗余 + `track_file.quality_score` | **中**：Pomelo 已有分档表，结构够用；缺 `channels`、`quality_score` 和「音质标签」统一生成规则 |
| 多来源挂载 | `track_sources` 挂在 track 下，raw 可丢弃 | `track_file` 可挂本地文件 / 服务器曲目 / 插件曲目；同一文件可拆成多首（CUE：start_ms / end_ms / cue_path） | **高**：Pomelo 无 CUE 整轨分轨模型；`track_file` 的主键支持同一 file 多 track |
| 跨设备稳定 ID | `tracks.id` 自增 int，无 uid | `track.uid`(TrackUid) 稳定 ID + `track.id` 本机 ID；用户数据表用 `track_uid` 而非本机 id | **高**：Pomelo 的收藏/播放记录/队列全部引用本机 `tracks.id`，换设备/重建库即失效；lekis 用 uid 做跨设备键 |

### 1.2 规范化拆表：艺人 / 专辑 / 流派

| 实体 | Pomelo | lekis | 差距 |
|---|---|---|---|
| 艺人 | `tracks.artists` 存 JSON 数组字符串，无实体表 | `artist`：name / sort_name / name_norm(UNIQUE) / mbid / aliases_json / artwork_id；`track_artist(track_id, artist_id, role, position)`；`album_artist(album_id, artist_id, position)` | **高**：Pomelo 无法按艺人聚合/跳转/合并同名艺人，多艺人角色（主唱/作曲等）无处存 |
| 专辑 | `tracks.album` 字符串 | `album`：title / title_norm / artist_line / year / mbid / artwork_id，`UNIQUE(title_norm, artist_norm)` | **高**：Pomelo 没有专辑实体，无法做专辑页/专辑封面/专辑级操作 |
| 流派 | `tracks.genre` 字符串 | `genre` + `track_genre` 多对多 | **中** |
| 封面 | `tracks.artwork` 存 URL 字符串，播放时现拉 | `artwork` 内容哈希去重（hash UNIQUE / source / width / height / palette_json），多表 `artwork_id` 外键引用 | **中高**：Pomelo 无封面缓存表、无调色板、无「专辑封面回退到首曲封面」 |
| 排序/搜索键 | `track_search_keys`（titleKey / artistKey / titleFirstChar / durationMs / versionTag） | `track.title_sort_key`（拼音）+ `search_index` FTS5（title / subtitle / keys：简体、拼音、全拼、首字母、罗马字） | **中**：Pomelo 有归一化键和版本否决，但无拼音/首字母/FTS5 全文索引 |

### 1.3 用户数据模型

| 能力 | Pomelo | lekis | 差距 |
|---|---|---|---|
| 收藏 | `favorites(track_id PK, position, created_at)` | `user_state(track_uid PK, loved, rating, play_count, last_played, updated_hlc)` | **中**：lekis 把 loved/rating/play_count 合并在按 uid 索引的用户态表，带 HLC；Pomelo 收藏是独立表、无评分 |
| 评分 | 无 | `user_state.rating`（1~5） | **中** |
| 播放记录 | `play_history(id, track_id, played_at, listened_ms, valid_play, completed)` | `play_event(id, track_uid, device_id, started_at, played_ms, completed, scrobbled)` | **低**：两边都按事件行存；lekis 多 device_id 和 scrobbled 标记（Last.fm 类） |
| 播放队列/游标 | `playback_queue(position, track_json)` + `playback_cursors` 单行（高频位置拆表，设计不错） | `playback_state` 单行（queue_json 只存本机 track.id + queue_index + position_ms + shuffle + repeat + volume） | **低**：Pomelo 的队列/游标拆表更细，但队列存整条 track JSON 而非本地 id，且**不存 volume / shuffle / repeat** 到该表（需确认是否在 settings） |
| 歌单 | 无歌单表（`MediaItem` 仅展示模型） | `playlist`（uid / name / kind static|smart / rules_json / folder_uid / deleted 墓碑）+ `playlist_item(playlist_id, position_key 序列 CRDT, track_uid, added_at)` + `playlist_folder` | **高**：Pomelo 无歌单持久化模型、无智能歌单、无歌单文件夹、无同步墓碑 |
| 智能歌单 | 无 | `smart.rs`：规则树 All/Any/Not，字段 Title/Artist/Album/Genre/Year/DurationMs/BitrateKbps/SampleRate/BitDepth/Codec/Loved/Rating/PlayCount/AddedAt/LastPlayed/QualityScore，操作 eq/ne/lt/le/gt/ge/contains/in/between，白名单列 + SQL 参数绑定 | **高**：完全空白 |
| 多设备同步 | WebDAV 整包备份/恢复（手动、单份 latest） | `sync_outbox(hlc, op_json)` + `sync_cursor(channel, device_id, last_hlc)` + HLC 合并 + 序列 CRDT 歌单位置 + 墓碑 | **高**：Pomelo 只有全量覆盖式备份，无增量同步/冲突合并；`docs/webdav-backup-plan.md` 已明确「只做手动备份/恢复」 |
| 歌词 | `LyricDoc` 运行时模型 + 解析/逐字；无歌词持久化表 | `lyrics(track_id, format, content, source, offset_ms, confidence, is_active)` 多版本 + 搜索索引 + 翻译缓存表 | **中高**：Pomelo 无歌词落库（每次重新拉）、无多版本/置信度/偏移/译文缓存 |
| 标签编辑/覆盖层 | 有 `audio_tag_writer`（写文件标签），无库内覆盖层 | `track.overlay_json`(TrackOverlay：补全结果) + `track_tag_overrides`(手工编辑) + `enrich_candidate` 待确认队列 | **中高**：Pomelo 直接写文件，没有「不改原文件的库内覆盖层」和「补全候选待确认」机制 |
| 离线下载 | 无持久化模型（仅 `media_cache_index` / `media_link_cache` 播放缓存） | `offline_download(track_id, source_id, cache_path, bytes, total_bytes, state, error)` + `stream_cache(track_id, source_id, cache_path, bytes, last_used)` LRU | **中高**：Pomelo 有流媒体代理缓存，但无用户主动离线下载状态机 |
| 库健康/重复检测 | 无 | `library_health.rs`：重复组（规范化键 + 2s 时长窗口 + MBID 冲突排除，挑保留版本）+ 健康问题类型 MissingCover/MissingLyrics/MissingTags/FakeLossless/Unreadable，分页查询 | **高**：完全空白 |
| 播客/电台 | 无 | `podcast` + `podcast_episode`（订阅/刷新/进度/已播放，合成 TrackId 不进 track 表）、`radio_station`（Radio Browser + 自定义，合成负数 TrackId） | **中**（产品能力，非本地库核心） |
| 统一库合并/拆分 | 有 `track_matcher` 自动归并（exact/rule/scored/new）+ 跨插件兜底追加来源，但无手动合并/拆分 | `unified.rs`：`merge_tracks` / `split_track_source` / `auto_merge_cross_source_tracks` / Chromaprint 指纹 + `unified_split_pair` 禁止再合并记录 | **中**：Pomelo 有自动匹配，缺人工纠错入口和音频指纹兜底 |
| 标签覆盖字段 | 无 | `track` 另有 composer / work / movement（v1.0.0 古典乐字段） | **低** |

### 1.4 数据模型层的工程差异

| 维度 | Pomelo | lekis | 备注 |
|---|---|---|---|
| 持久化 | drift (SQLite)，schema v5，`PRAGMA foreign_keys = ON` | rusqlite + 19 个只增不改的 SQL 迁移文件 | 两边都成熟；lekis 的 `lekis_norm` SQLite 自定义函数用于规范化去重 |
| 列表 vs 详情 | `Track` 单一模型，列表也带全部字段 + `raw` | `Track`(详情) 与 `TrackRow`(列表精简：artist_line / quality_badge / loved / is_local) 分离 | 大数据量列表返回更轻；Pomelo 列表模型偏重 |
| 事实源 | 媒体库唯一事实源，收藏/历史/队列都引用 `tracks.id` | `track_uid` 跨设备稳定，本机 id 仅本地 | 见 1.1 |
| 备份 | zip 分包（manifest + 按功能 JSON），format 4 强校验，WebDAV | `backup.rs` 全量 JSON 备份/恢复 | Pomelo 备份设计不差，缺的是增量同步与 uid |

## 2. 本地库之外的主要差距（按产品能力）

> 这些不是数据模型问题，但同一份对比里容易一起看，列出来供排期参考。

### 2.1 音源与本地文件接入

- **网络文件系统**：SMB / WebDAV / NFSv3 / SFTP、DLNA/UPnP 发现（mDNS/WS-Discovery/SSDP）、本地文件夹扫描、桌面拖拽导入 —— Pomelo 完全没有本地媒体库接入，只有在线插件。这是**最大的产品定位差距**（见 `docs/local-library-plan.md` 只有「插件曲目归一」，不是「本地文件扫描」）。
- **媒体服务器**：Navidrome/OpenSubsonic、Jellyfin、Emby、Plex（PIN 登录）客户端 —— Pomelo 无。
- **CUE 整轨**、`audio_json` 音频属性探测、Chromaprint 指纹、`file.tag_hash` 增量扫描、共享扫描索引 `.lekis/index` —— Pomelo 无。
- **外部歌单导入**：iTunes XML / Spotify JSON & CSV 按元数据匹配 —— Pomelo 无。

### 2.2 播放与音频

- Rust 原生解码（FLAC/ALAC/WAV/AIFF/Opus/OGG/MP3/AAC/APE/TTA/DSD/CUE）、样本级无缝播放、Windows WASAPI 独占、Linux ALSA 直出、Android USB DAC 比特完美 —— Pomelo 用 media_kit/mpv，无独占输出/无缝/DSD/APE。
- ReplayGain（EBU R128 扫描 + 防削波）、10 段 EQ（Pomelo 已有均衡器基础模型/界面，需对照功能完整度）。
- 播放速度（WSOLA 0.5×–3.0× 保调）、投屏（Chromecast/DLNA）与 DLNA 接收端 —— Pomelo 无。

### 2.2.1 为什么 lekis 不用 mpv（记录，供以后参考）

lekis 是本地 / NAS 无损曲库播放器，需要**样本级控制**：无缝播放（PLY-01）、WASAPI 独占（PLY-05）、ALSA 直出、Android USB DAC 比特完美（AAudio + 纯 Rust `usbfs`）、APE/TTA/DSD/CUE 解码、EBU R128 响度、WSOLA 变速、交叉淡变。这些依赖解码样本与输出设备的直接控制，mpv/libmpv 难以或无法保证；其架构文档把 libmpv 留给「独立视频播放后端」，说明不是排斥 mpv，而是音频与视频管线分开。

Pomelo 的定位是在线多音源播放器，mpv 提供 HTTP 流 / Range / headers 透传 / 广泛编码兼容 / 跨平台一致，方案文档已把 Rust 核心列为不做（见 `docs/local-library-model-refactor.md` §7）。**以后如需补齐**，按单点评估：无缝播放可看 mpv `gapless-audio`；独占输出可看 `--ao=wasapi` 选项；不整体替换播放内核。本节仅记录，不排期。

### 2.2.2 QuickJS 插件运行时对比（记录，供以后参考）

两边都用 QuickJS，但宿主接入方式不同：

| 维度 | lekis（`lekis-plugin-host`，Rust） | Pomelo（`packages/quickjs_engine` + `lib/features/plugins/runtime/`） |
|---|---|---|
| 宿主与接入 | Rust crate，`rquickjs` 0.14（vendored `rquickjs-sys` 0.14.0 内嵌 QuickJS C 源码；为 Android 交叉编译手补 3 个绑定文件） | Dart，通过 FFI 调用 QuickJS-NG 0.14.0 的 C 桥接库（`quickjs_c_bridge_plugin`） |
| 引擎版本 | rquickjs 0.14.0 内嵌 QuickJS（具体上游版本未核实） | QuickJS-NG `ng-0.14.0`（`native/CMakeLists.txt`） |
| 执行模型 | 每次调用在 `spawn_blocking` 线程**从源码重建** `rquickjs::Runtime`/`Context`（一次性上下文），同插件调用异步锁串行；`JsPoolConfig`（最多复用 64 次、空闲 120s）缓解重建开销 | 每插件一个常驻**独立 Dart Isolate**，同插件调用经 worker 串行；超时/死循环直接 `isolate.kill` 后重建，Isolate 内状态丢失 |
| 超时与限制 | `set_interrupt_handler` + 15s deadline；内存 64MB；JS 栈 1MB；宿主 API 靠请求自身超时 | Isolate 级超时后杀 Isolate；栈默认 1MB、内存上限可配；单插件单次调用超时（见 `plugin-format.md` §7） |
| 异步/Promise | 同步执行，宿主手动反复跑 `Promise::finish()` 的 job 队列直到 Promise 落定；`host.http` 在 Rust 侧同步阻塞 | QuickJS 扩展驱动 Promise（`handle_promises` / `fetch` / `xhr`），LX HTTP 走 XHR 扩展 |
| 模块模式 | ES 模块优先，失败且含 `import/export` 时按模块求值，否则按普通脚本 | 统一函数包裹注入 `pm`/`require`/`__musicfree_require`/`module`/`exports`/`console`/`env`/`URL`/`process`；`URL` 无实现 |
| 插件格式 | 自有 `plugin.schema.json` + `runtime: js / wasm / rule / none`；MyGO 兼容归一化；Android 原生 dex 插件（默认禁用） | PM（自有）、MusicFree、LX 三种格式兼容；只有 JS 运行时 |
| 多运行时 | JS（rquickjs）、WASM（`wasmi`，WIT ABI）、声明式 Rule（JSON 规则，纯 Rust 解释）、Android 原生插件 | 仅 JS（QuickJS）；文件源是宿主内置 `FileSource`，不是插件 |
| 能力与权限 | 能力即导出函数（JSON 进 JSON 出）；宿主 API（`host.http`/`host.storage` 等）每次经 `permission::Permissions` 检查 | 能力按 `kPmCapabilities` 声明校验；宿主注入 `pm` + `fetch`/XHR 扩展；插件存储走 `plugin_storage.dart` |
| 安全边界 | 内存上限 + 中断回调；WASM 无文件系统/环境变量/socket；Ed25519 清单签名 | Isolate 隔离 + 超时杀 Isolate；插件只能经注入的宿主 API 访问网络/存储 |

结论：lekis 的「一次性上下文」换干净堆，Pomelo 的「常驻 Isolate」换插件内状态（LX `lx` 全局、模块缓存等）；lekis 的插件面更宽（WASM/Rule/原生），Pomelo 的兼容面更宽（MusicFree + LX 生态）。lekis 方案与 Pomelo 的 Dart FFI + Isolate 方案没有直接可移植性；能借鉴的是**能力/权限校验粒度**和「调用超时 + 内存上限」的约束思路。**本节仅记录，等以后再说。**

### 2.3 体验与界面

- 车载大屏模式 / Android Auto、黑胶与随身听视觉、桌面悬浮歌词（Direct2D/GTK3/CoreAudio）、F11 全屏舞台、AI 歌词翻译、4 语界面（en/zh-CN/zh-TW/ja）—— Pomelo 无（Pomelo 有响应式框架与逐字歌词基础）。
- 局域网遥控（Lekis Connect）、Windows 单实例唤醒与在线自更新 —— Pomelo 无。
- 库健康 / 重复检测 / 智能歌单 / 播客 / 电台页面 —— Pomelo 无。

### 2.4 插件体系（Pomelo 反而领先的部分）

- Pomelo 兼容 **MusicFree + LX** 两种第三方插件格式（生态现成），lekis 是自有 `plugin.json` + 能力函数 + 声明式 JSON 规则 + WASM，**两边格式不兼容**。
- lekis 值得借鉴的工程点：
  1. `plugin-sdk/schema/plugin.schema.json` 作为清单唯一 schema，Rust 端 `PluginManifest` 对齐；
  2. 插件权限模型：默认零权限、`permissions.network` 域名白名单 + HTTPS、重定向逐跳检查、`granted_json` 记录用户实际授权；
  3. Ed25519 签名校验 + SemVer 更新检查 + 社区规则仓库 `index.json` 分享码；
  4. `wasmi` WASM 沙箱作为 JS 之外的插件运行时。
- Pomelo 的 `docs/plugin-format.md` 正文在独立插件仓维护，主仓只有指针，缺少 schema 与签名校验（可按需借鉴，不必照搬）。

## 3. 建议优先级（结合 Pomelo 定位取舍）

> 原则：Pomelo 的差异化是「在线多音源 + MusicFree/LX 兼容」，不应为了追平 lekis 而转型成本地 NAS 播放器。以下按「对本地库模型收益 / 成本」排序。

### P0：本地库数据模型的结构性欠账（改动小、影响大）

1. **给 `tracks` 加跨设备稳定 `uid`**：新增 `uid TEXT UNIQUE`，收藏/播放记录/队列逐步改为按 uid 关联（或至少持久化 uid 以便将来迁移）。这是所有同步/备份/换设备能力的前置。
2. **把 `album` / `artists` 从字符串升级为实体表**：`artists`、`albums`、`track_artists`（带 role/position），保留现有 `tracks.artists` 作展示冗余。否则专辑页、艺人页、按艺人筛选都做不了。
3. **补 `tracks` 缺失的元数据字段**：`track_no`、`disc_no`、`year`、`sort_title`、`title_sort_key`（拼音/首字母）、`composer`/`work`/`movement`。`releaseDate` 目前是字符串，建议拆出 `year`。
4. **封面去重与缓存表**：`artwork(hash UNIQUE, source, width, height, palette)`，`tracks.artwork_id` 外键；专辑封面回退到首曲封面。现在 `artwork` 只是 URL 字符串，离线/失效即裂图。
5. **歌词落库**：`lyrics(track_id, format, content, source, offset_ms, confidence, is_active)` + 译文缓存；避免每次播放重新拉取、支持多版本切换。

### P1：用户数据与歌单（补齐模型缺口）

6. **歌单持久化模型**：`playlists` + `playlist_items`（建议按 `position` 或 `position_key`），先支持静态歌单，再接智能歌单规则引擎（可参考 `smart.rs` 的白名单字段 + 参数化 SQL 思路，注意别照抄代码）。
7. **评分与用户态合并**：`user_state` 或扩展 `favorites`，补 `rating`、`play_count`、`last_played`；`play_history` 增加 `device_id` 与 `scrobbled`（为 Last.fm 类扩展留口）。
8. **库内覆盖层 + 补全候选**：`track_tag_overrides` / `overlay_json`（不改原文件）+ `enrich_candidate` 待确认队列，与现有 `audio_tag_writer` 的「写回文件」形成「先改库、确认后写文件」两步。
9. **离线下载状态机**：`offline_download(track_id, source_id, cache_path, bytes, total_bytes, state, error)`，复用现有媒体缓存目录。

### P2：本地库能力（产品定位相关，按需选做）

10. **库健康与重复检测**：重复组（规范化键 + 时长窗口 + 版本否决，复用 `track_matcher`）+ 问题分类（缺封面/缺歌词/缺标签/假无损/不可读）。
11. **统一库人工合并/拆分**：在现有 `track_matcher` 自动归并之上，加 `mergeTracks` / `splitSource` 和「禁止再合并」记录；音频指纹作为可选兜底。
12. **文件层抽象**：若确定要做本地文件/NAS 接入，再引入 `file` 表（source_id/path/size/mtime/tag_hash/scan_state/audio_json）与 `source` 表（local/SMB/WebDAV/NFS/SFTP/媒体服务器）；这是大工程，不建议在未明确产品方向前动。
13. **播客/电台**：独立实体表 + 合成 TrackId，不污染 `tracks`（lekis 的做法值得照搬思路）。

### 不建议照搬的部分

- 全面 Rust 核心化（解码/独占输出/DSD/无缝）—— 与 Pomelo 的 media_kit 路线冲突，成本极高（原因与以后可单点评估的方向见 §2.2.1）。
- 把 QuickJS 运行时换成 Rust/rquickjs 或引入 WASM/Rule 多运行时 —— 现有 Dart FFI + Isolate 模型已支撑 PM/MusicFree/LX 兼容，重写收益低（对比见 §2.2.2，以后再说）。
- HLC 多设备同步与 CRDT 歌单位置 —— 除非 Pomelo 明确要做多端同步，否则先有 `uid` + 手动备份即可。
- 车载/悬浮歌词/投屏/AI 翻译 —— 与当前定位无关，按用户需求再排。

## 4. 参考来源（lekis-music @ 2026-12-14，v1.3.1）

- 数据库 schema：`core/crates/lekis-library/migrations/0001_init.sql` 及 `0006`~`0018` 迁移
- 类型模型：`core/crates/lekis-types/src/model.rs`、`ids.rs`
- 统一库：`core/crates/lekis-library/src/unified.rs`、`scanned.rs`
- 智能歌单：`core/crates/lekis-library/src/smart.rs`
- 库健康/重复：`core/crates/lekis-library/src/library_health.rs`
- 播放会话：`core/crates/lekis-library/src/playback_state.rs`
- 插件 SDK：`plugin-sdk/README.md`、`plugin-sdk/schema/plugin.schema.json`
- Pomelo 对照：`lib/features/library/data/tables.dart`、`lib/shared/models/track.dart`、`track_source.dart`、`lib/features/library/data/track_library_repository.dart`
