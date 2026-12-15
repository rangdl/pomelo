# 本地媒体库与多音源 · 设计方案

> 状态：**全部阶段已实现，并在 2026-12-15 完成语义收紧**（模型、匹配器、入库仓库、按来源取链、备份改造、收藏/播放记录拆表、队列关联）
> 目标：把「插件返回的曲目」归一成本地媒体库实体（`Track` + `TrackSource` + `TrackVariant`），
> 同一首歌的多个音源作为多条播放来源挂在同一条 `Track` 下，并支持跨来源切换。
> 关联方案：[WebDAV 备份](webdav-backup-plan.md)（备份包的 section 已按本文改造）。

## 2026-12-15 语义收紧（以本文为准）

1. **`Track.id` 是 `int?` 本地媒体库主键**：插件返回的新曲目 `id = null`，插件内 id 保留在
   `TrackSource.id`；入库后 `id` 填充为 `tracks.id`。不再有临时 id（`tmp:<uuid>`）或字符串 id。
2. **收藏与播放记录彻底分表**：`favorites(track_id, position, created_at)`、
   `play_history(id, track_id, played_at, listened_ms, valid_play, completed)`。
   播放记录一次播放会话一行，历史列表（按曲目去重、每页 30 条分页）与听歌统计
   （按所选天数聚合，7/30/90/365 天）都从 `play_history` 派生。
3. **媒体库是唯一事实源**：收藏、播放记录、播放队列的 `track_id` 都引用 `tracks.id`；
   播放队列入队时按来源 identity 关联媒体库（命中用库实体替换），播放时未入库曲目异步入库
   并回写队列与 `nowPlaying`。
4. **上游来源回写**：跨插件兜底成功后把新来源追加到 `track_sources`；
   播放地址缓存键改为「本地 id 或来源 identity + 来源 identity + 实际音质」，不再拼歌手名。
5. **不兼容旧版数据格式**：删除 `json_to_sqlite_migrator.dart` 与 `legacy_json_rescue.dart`；
   v4→v5 迁移只丢弃不符合新结构的数据（旧 history 行、旧统计桶、无法按新格式解析的队列行），
   符合新结构的收藏与队列行保留。`track_adapter.dart` 只认带 `trackSources` 的新格式。
6. **外键启用**：磁盘库与内存库都设置 `PRAGMA foreign_keys = ON`。

### 已完成（2026-12-08）

| 阶段 | 产出 | 测试 |
|---|---|---|
| 1 | `lib/features/plugins/compat/track_matcher.dart`：归一化 / 版本否决 / 规则合并 / 打分 | `test/plugins/track_matcher_test.dart`（16） |
| 2 | `lib/shared/models/track_source.dart`；`Track` 改为持有 `trackSources`；`track_adapter.dart` 只读写新结构 | `test/plugins/track_source_test.dart`（17） |
| 3 | `lib/features/library/data/{database,tables}.dart`（drift，schema v5） | `test/library/track_library_repository_test.dart` |
| 4 | `lib/features/library/data/track_library_repository.dart`：入库事务 + 内存索引 + 四级匹配；`library_store.dart` 改为委托 | `test/library/track_library_repository_test.dart`（10） |
| 5 | `source_resolver.dart` 按 `trackSources` 逐来源取链；`mediaKey` 带来源；`switchSource()` + 播放页「切换播放来源」入口 | `test/playback/source_resolver_test.dart`（新增 2 条） |
| 6 | `lib/features/backup/data/library_backup_sections.dart`；`BackupRepository` 四个库内 section 走 SQLite，快照/回滚改为导出 JSON | `test/backup/*`（改造 6 条 + 新增 1 条） |

`flutter analyze` 零问题；`flutter test` 当时 442 通过（当前 845，以实际运行为准）。

### 实现期发现的偏差

1. `Track.raw` 的兼容 getter 保留了下来（供 compat 层内部使用），
   `test/architecture/layer_rules_test.dart` 因此需要排除 `*.g.dart`——
   drift 生成的 `TrackSourcesCompanion.raw` 会与 `Track.raw` 同名误伤。
2. 入库后 `Track.id` 变为本地自增 id（`int?`），不再是插件内 id。所有按 `Track.id`
   比较的地方（并发测试等）需改看 `primarySource.id` 或 `Track.identity`。
3. `mediaKey` 的语义已改变：有 `sourceKey` 的同一首歌在不同插件下**共用**缓存键
   （对应「同 sourceKey 视为同一 id」的决策）；只有无 `sourceKey` 的来源才按插件隔离。
4. `AudioQuality` 与统一档位（`128k/320k/flac/flac24bit`）目前是两套枚举并存：
   `TrackVariant.qualityKey` 用统一档位，播放层仍用 `AudioQuality`，
   `qualityKeyOf` / `qualityFallbackOrder` 负责桥接。



---

## 0. 已确认决策（评审结论）

1. **`Track` 是本地媒体库的唯一实体**，`Track.id` 由本地生成（自增整数），与插件无关。
2. **音质档位统一为 `128k / 320k / flac / flac24bit`**；MusicFree 的 `low/standard/high/super` 在兼容层转换。
3. **`TrackSource` 上的 `identity` 是计算属性，不落盘**：由 `(sourceKey, id)` 或 `(pluginId, id)` 实时拼出。
4. **不引入 `sourceIdSpace` 字段**：`TrackSource.identity` 只看 `sourceKey` 是否非空；
   跨插件同 `sourceKey` 默认认为 id 语义一致（用户已确认接受该风险）。
5. **入库分两级匹配**：
   - 内存索引（本次会话内，入库成功后记录 identity → trackId；命中同样落库合并）；
   - 落库匹配（精确 → 规则合并 → 打分 → 新建）。
6. **合并阈值**：规则式完全匹配优先；否则打分 `≥0.9` 自动合并，`0.6~0.9` 新建并记录疑似，`<0.6` 新建。
7. **版本差异是否决条件**（`live` / `remaster` / `remix` / `伴奏` / `翻唱` 等），不参与打分。
8. **`raw` 只在 `compat/` 读写**，且视为可丢弃缓存（反序列化失败可降级，不阻塞播放）。
9. **`TrackSource` 的可用状态是派生的，不落库**：插件被卸载/禁用时标记无效，插件恢复后自动恢复。
10. **settings.json 与插件 KV 存储本次不迁移**（见 §9）。

---

## 1. 现状盘点（改造前，历史记录）

### 1.1 现有模型

`lib/shared/models/track.dart:5` 的 `Track` 目前是「一首歌 = 一个来源」的扁平结构：

```
Track
 ├ id           曲目在所属插件内的唯一 id
 ├ title / artists / album / artwork / duration / genre / releaseDate
 ├ bitrate      码率（单值）
 ├ format       格式（单值）
 ├ pluginId     来源插件 id
 ├ sourceKey    音源标识
 ├ identity     去重键（pluginId:id 或 sourceKey:id）
 └ raw          插件原始条目（不透明）
```

现有 `identity` 生成规则（`lib/features/plugins/compat/track_adapter.dart:201`）：

```dart
String? _identityOf(Map raw, TrackOrigin origin, String? sourceKey, String id) {
  if (id.isEmpty) return null;
  if (!origin.isPm) return '${origin.pluginId}:$id';        // MF / LX：插件隔离
  if (sourceKey == null || sourceKey.isEmpty) return null;
  return origin.sharedSourceKeys.contains(sourceKey)
      ? '$sourceKey:$id'                                     // PM + shared：跨插件共享
      : '${origin.pluginId}:$sourceKey:$id';                 // PM + private：插件隔离
}
```

### 1.2 现存问题

| 问题 | 位置 | 后果 |
|---|---|---|
| 一首歌只能有一个来源 | `track.dart` 全结构 | 兜底时无法列举「这首歌已经有哪些来源」 |
| 兜底把主插件 raw 交给候选插件 | `player_actions.dart` 兜底分支 | 依赖字段巧合，跨生态基本无效 |
| `bitrate`/`format` 是单值 | `track.dart:15-16` | 无法表达「同一来源有 128k/320k/flac 多档」 |
| `identity` 落盘 | `trackToJson` | 规则一变，存量数据与计算值不一致 |
| `identity` 依赖 `isPm` / `sharedSourceKeys` | `_identityOf` | 需要把插件信息塞进 Track 才能算 |

### 1.3 现有持久化（改造前）

> 本节记录改造前的迁移对象，2026-12-15 起旧 JSON 兼容路径已删除；当前运行时以 `library.sqlite` 为准。

| 文件 | 内容 | 本方案是否迁移 |
|---|---|---|
| `favorites.json` | 收藏曲目 | ✅ |
| `history.json` | 播放历史（上限 200） | ✅ |
| `playback_state.json` | 播放快照（队列 + 位置） | ✅ |
| `plugins/plugins.json` | 插件记录 | ✅ |
| `settings.json` | 24 个扁平设置键 | ❌ 保留 JSON 文件 |
| `plugins/storage/*.json` | 插件 KV | ❌ 保留文件（worker 同步桥；备份随 `plugins` 一起打包） |
| `media_links.json` | 播放链接缓存 | ❌ 保留文件 |
| `fonts/` | 自定义字体 | ❌ 保留文件 |

---

## 2. 模型

### 2.1 结构

```
Track（本地媒体库实体）
 ├ id            本地自增 id（`int?`），未入库为 null，永不变
 ├ title / artists / album / artwork / genre / releaseDate / duration
 └ trackSources  播放来源，按优先级排序，至少一条

TrackSource（一条播放来源）
 ├ id            插件内曲目 id
 ├ pluginId      来源插件 id
 ├ sourceKey     音源标识（MF/LX 可为空）
 ├ raw           插件原始条目（仅 compat 读写，可丢弃）
 ├ variants      该来源下的音质档位
 └ identity      getter：由 (sourceKey, id) 或 (pluginId, id) 计算，不落盘

TrackVariant（一个音质档位）
 ├ qualityKey    128k / 320k / flac / flac24bit
 ├ bitrate       kbps（无损可为空）
 ├ sampleRate    采样率（无损）
 ├ bitDepth      位深（无损）
 ├ format        mp3 / flac / m4a / opus ...
 └ available     该档位是否可用
```

### 2.2 `identity` 规则

```dart
class TrackSource {
  String get identity {
    if (id.isEmpty) return '';
    final key = sourceKey;
    if (key != null && key.isNotEmpty) return '$key:$id';   // 有 sourceKey：跨插件共享
    final plugin = pluginId;
    if (plugin != null && plugin.isNotEmpty) return '$plugin:$id';  // 无 sourceKey：插件隔离
    return id;
  }
}
```

- **有 `sourceKey` 即跨插件共享**：`kg:123` 在两个都声明 `kg` 的插件间视为同一首；
  与插件格式无关（PM 条目未带 `source` 时取插件主音源 key，MusicFree 多源插件同理）。
- **`sourceKey` 为空时**（MF / LX 私有源、或聚合插件无法确定主源时），走 `pluginId:id`。
- **风险**：两个插件同 `sourceKey` 但 id 语义不同会误合并。已确认接受；
  当前未单独记冲突 warning，精确查库命中多条时按 `track_sources.id` 升序取第一条归属。
- `Track` 保留便捷 getter `String get identity => primarySource?.identity ?? ''`，
  让现有调用点少改。

### 2.3 `bitrate` / `format` 的位置修正

**不是一个来源一个值，而是一个来源下多档。** 现有 `PluginSource.qualities`
（`plugin_source.dart:14`）声明「该源支持哪些档位」；`raw['qualities']`
（`source_adapter.dart:52`）带各档直链。`TrackVariant` 是这两者的强类型化；
当前 `variantsOf` 从条目 `raw['qualities']` 解析 `qualityKey` 与 `format`，
`bitrate` / `sampleRate` / `bitDepth` 字段仅在消息/库表结构预留，插件条目暂未填充。

| 现有位置 | 新位置 |
|---|---|
| `Track.bitrate` / `Track.format`（单值） | `TrackVariant.bitrate` / `.format` |
| `PluginSource.qualities`（档位列表） | 生成 `TrackVariant` 的候选集 |
| `raw['qualities']`（档位 → url） | `directSourceOf` 继续读，不变 |

### 2.4 `sourceKey` 的档位映射（兼容层）

| 内部统一 | MusicFree 原始 | PM / LX 原始 |
|---|---|---|
| `128k` | `low` | `128k` |
| `320k` | `standard` | `320k` |
| `flac` | `high` | `flac`（或 `super`） |
| `flac24bit` | `super` | `flac24bit` |

转换在 `compat/` 完成；`TrackVariant.qualityKey` 只存统一值。

### 2.5 `raw` 的生命周期

- 只在 `compat/` 读写（架构硬规则 3）。
- **视为可丢弃缓存**：反序列化失败、插件版本不匹配时置空，Track 仍可展示，播放时按 `pluginId + id` 重新调插件补全。
- 播放时若某来源插件不可用/取链失败，取链循环会跳过该来源并继续其他来源（见 §6.1）。

---

## 3. 数据库设计（drift + SQLite）

### 3.1 表结构

```sql
-- 本地媒体库实体
CREATE TABLE tracks (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  title         TEXT    NOT NULL,
  artists       TEXT    NOT NULL,          -- JSON 数组，如 ["周杰伦"]
  album         TEXT    NOT NULL DEFAULT '',
  artwork       TEXT    NOT NULL DEFAULT '',
  genre         TEXT    NOT NULL DEFAULT '',
  release_date  TEXT    NOT NULL DEFAULT '',
  duration_ms   INTEGER,                   -- 可空：部分插件不返回时长
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL
);

-- 播放来源：一条 Track 可有多条
CREATE TABLE track_sources (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id     INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  plugin_id    TEXT    NOT NULL,
  source_key   TEXT,                       -- 可空：MF / LX 私有源等
  source_id    TEXT    NOT NULL,
  raw          TEXT    NOT NULL,           -- 仅 compat 读写
  match_kind   TEXT    NOT NULL,           -- exact / rule / scored / created
  match_score  REAL,                       -- 打分匹配时记录，便于回溯
  priority     INTEGER NOT NULL DEFAULT 0,
  created_at   INTEGER NOT NULL            -- 入库时间（毫秒）
);
-- 精确匹配索引（两条，按 sourceKey 是否为空二选一）
CREATE INDEX idx_source_shared  ON track_sources(source_key, source_id) WHERE source_key IS NOT NULL;
CREATE INDEX idx_source_private ON track_sources(plugin_id, source_id)  WHERE source_key IS NULL;

-- 音质档位
CREATE TABLE track_variants (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  source_pk   INTEGER NOT NULL REFERENCES track_sources(id) ON DELETE CASCADE,
  quality_key TEXT    NOT NULL,            -- 128k / 320k / flac / flac24bit
  bitrate     INTEGER,
  sample_rate INTEGER,
  bit_depth   INTEGER,
  format      TEXT,
  available   INTEGER NOT NULL DEFAULT 1
);

-- 归一化派生键：模糊匹配的索引来源，与 tracks 一对一
CREATE TABLE track_search_keys (
  track_id         INTEGER PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  title_key        TEXT    NOT NULL,
  artist_key       TEXT    NOT NULL,
  title_first_char TEXT    NOT NULL,
  duration_ms      INTEGER,
  version_tag      TEXT    NOT NULL DEFAULT ''
);
CREATE INDEX idx_title_key   ON track_search_keys(title_key);
CREATE INDEX idx_first_char  ON track_search_keys(title_first_char, duration_ms);

-- 收藏（与播放记录分表）
CREATE TABLE favorites (
  track_id   INTEGER PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  position   INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_favorites_order ON favorites(position);

-- 播放记录：一次播放一行，历史列表与听歌统计的共同数据源
CREATE TABLE play_history (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id    INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  played_at   INTEGER NOT NULL,
  listened_ms INTEGER NOT NULL DEFAULT 0,
  valid_play  INTEGER NOT NULL DEFAULT 0,
  completed   INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX idx_history_recent ON play_history(played_at DESC);
CREATE INDEX idx_history_track  ON play_history(track_id, played_at DESC);

-- 播放快照（单行，旧格式；v3 起播放队列/游标已拆表）
CREATE TABLE snapshots (
  kind    TEXT    PRIMARY KEY,             -- playback
  payload TEXT    NOT NULL                 -- PlaybackSnapshot.toJson 的 JSON
);

-- 播放队列（v3 起）
CREATE TABLE playback_queue (
  position   INTEGER PRIMARY KEY,          -- 队列下标，0 开始连续
  track_json TEXT    NOT NULL              -- trackToJson() 的 JSON
);

-- 播放游标：单行，id 恒为 1（v3 起）
CREATE TABLE playback_cursors (
  id          INTEGER PRIMARY KEY,
  queue_index INTEGER NOT NULL,
  position_ms INTEGER NOT NULL,
  duration_ms INTEGER,
  mode        TEXT    NOT NULL
);

-- 插件记录（整条 JSON，避免拆 30+ 嵌套字段）
CREATE TABLE plugins (
  id       TEXT    PRIMARY KEY,
  payload  TEXT    NOT NULL,                -- PluginRecord.toJson 的 JSON
  enabled  INTEGER NOT NULL DEFAULT 1,
  position INTEGER NOT NULL DEFAULT 0
);

-- 迁移标记
CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
```

### 3.2 为什么 `plugins` 不拆列

`PluginRecord` 有 30+ 字段，其中 `qualitys` / `hints` / `auth` / `sources` /
`settingsSchema` 都是嵌套结构。拆列收益低、迁移风险高，且插件的读写本来就是
「整表替换」（`plugin_repository.dart` 的 `_save`）。整条 payload 存一行即可，
另用 `position` 列保住用户拖动排序的顺序。
**`auth` 是敏感数据，导出备份时必须按 `includeCredentials` 开关剔除。**

插件记录与播放快照自 v0.8.3 起**运行时也读写这两张表**（曾经运行时读
`plugins.json` / `playback_state.json`、备份读库表，导致备份里的插件段永远为空，
详见 `docs/pitfalls.md` §13）。

### 3.3 派生但不落库的字段

| 字段 | 计算方式 | 为什么不落库 |
|---|---|---|
| `TrackSource.identity` | 一行 getter | 规则变了要重算全库；且旧数据缺信息无法反推 |
| `TrackSource.state` | 不落库；取链时按插件记录实时判断 | 插件重装后应自动恢复，不应留旧状态 |
| `TrackSource.variants` 的可用性 | 由插件条目 `qualities` 解析时写入 `available` | 同源不同档可用性目前不在取链时回写 |

---

## 4. 匹配与入库流程

### 4.1 两级匹配

```
插件返回条目
   │
   ├─ compat 转换 → 内存 Track + 1 条 TrackSource（identity 现算）
   │
   ├─ ① 内存索引（本次会话，不落库）
   │     Map<identity, trackId>（入库成功后记录）
   │     命中 → 直接走合并并落库（新来源与补全字段都会写回）
   │     未命中 → 保持 `id = null`
   │
   └─ ② 用户产生持久化意图（收藏 / 播放入库；加入队列只查不写）
         ├─ 该 Track 已落库（`id != null`）→ 直接写 track_sources（复用 track_id）
         └─ 未落库 → 入库事务：
              a) identity 精确查库（见 §4.2）
              b) 版本否决（见 §4.3）
              c) 规则合并（见 §4.4）
              d) 打分合并（见 §4.5）
              e) 都不中 → 新建 Track + TrackSource
```

**为什么只在持久化意图时入库**：搜索一次返回 50 条、首页推荐每次刷新几百条，
全部入库会让库在几天内涨到几万条用户从未点过的歌；且每次入库都要匹配。
按意图入库，匹配频率 = 用户真实操作次数。加入队列时只查不写：媒体库已有的曲目
直接用库实体替换队列项（标题等以库为准），没有的保留 `id = null`，等真正播放时
再异步入库并回写队列与 `nowPlaying`。

**内存索引的边界**：只在同一次会话内有效，重启失效。可接受，因为需要跨会话
稳定的只有已落库数据。入库后由 `QueueLibraryLinker` / 播放流程把 `id` 回填到队列项。

### 4.2 精确匹配

```sql
-- sourceKey 非空（PM）
SELECT track_id FROM track_sources
WHERE source_key = ? AND source_id = ?;

-- sourceKey 为空（MF / LX）
SELECT track_id FROM track_sources
WHERE plugin_id = ? AND source_id = ?;
```

命中即结束，不打分。这是唯一能跨插件的精确路径（`sourceKey` 相同）。

### 4.3 版本否决

在打分之前执行。提取版本标记，两边不一致则判为不同：

`live` / `现场`、`remaster` / `重制`、`remix` / `混音`、`acoustic` / `不插电`、
`instrumental` / `伴奏`、`demo`、`cover` / `翻唱`、`deluxe` / `豪华版`。

归一化时**版本词要单独剥离出来存进 `version_tag`**，不能直接扔掉，否则
`晴天` 与 `晴天 (Live)` 的 `title_key` 相同会被误合并。

### 4.4 规则合并（快速通道）

满足全部条件时直接合并，不受打分阈值限制：

```
title_key 完全相等
且 歌手集合一致（忽略顺序与大小写，允许单边包含）
且 版本标记一致（版本否决已在前面执行）
且 (两边都有 duration 时 |差| ≤ 5s；任一方缺失则不否决)
```

理由：项目里时长经常缺失（`playback_store.dart:17-20` 明确说酷狗等插件
条目不带时长）。若「缺失即否决」，明确同曲的条目永远合不上。

### 4.5 打分合并

仅在规则合并未命中时执行，且只对**候选集**打分（见 §4.6）。

| 条件 | 权重 |
|---|---|
| 标题完全相等或互相包含 | +0.3（否则字符集子集 +0.2） |
| 艺术家集合完全一致 | +0.3（否则有交集 +0.2） |
| 时长差 ≤ 10s | +0.2 |
| 时长差 ≤ 30s | +0.1 |
| 歌手名出现在标题 | +0.1 |
| 候选歌手名出现在标题 | +0.05 |

阈值：

| 置信度 | 处理 |
|---|---|
| ≥ 0.9 | 自动合并（`match_kind = scored`） |
| 0.6 ~ 0.9 | **不合并**，新建 Track（当前只在 `MatchResult.reason` 里说明，不落库 `suspected_match`） |
| < 0.6 | 新建 Track |

> 该打分规则参考 Spotube 的 `RealNewPipeAudioAPI.transformVideo`，但阈值
> 不同：Spotube 用于「从搜索结果挑候选」，错了用户换个源即可；本方案用于
> 「合并实体」，错了不可逆，所以门槛更高，并增加版本否决。

### 4.6 候选集裁剪（避免全表打分）

**一万条数据不会打分一万次。** 候选集由索引查询得出，通常 0~10 条：

```sql
-- 主查询：归一化标题
SELECT DISTINCT track_id FROM track_search_keys
WHERE title_key = ? LIMIT 50;

-- 兜底查询：标题对不上时，按首字 + 时长区间
SELECT DISTINCT track_id FROM track_search_keys
WHERE title_first_char = ?
  AND duration_ms BETWEEN ? AND ? LIMIT 50;
```

`title_key` 走 B-tree 索引，一万条约 13 次比较。若进一步优化，可在启动时把
`track_search_keys`（几列，一万条约 1~2 MB）读进内存 `Map`，查表变成 O(1) 哈希，
入库后增量更新。

**不会退化为全表**：候选为空且仍要合并的唯一场景是「用户手动标记同一首」，
那走手动合并路径，不做全表打分。

### 4.7 合并时的字段处理

- **新来源追加** `TrackSource`，已有 source 的 identity 完全不受影响。
- **展示字段只补空，不覆盖**：新来源带来的非空字段填入库里为空的字段；
  已有值保留。否则「晴天」合并后标题被另一来源冲掉。
- 参考 `plugin_repository.dart` 的 `mergeUserSettings`（用户设置不被插件更新冲掉）。

---

## 5. 归一化规则

### 5.1 `title_key` 的生成

```dart
// track_matcher.dart：computeMatchKeys
// 1. 小写化后先提取版本标记并剥离版本词（必须在去括号之前）
// 2. 去括号内容（中英文圆括号/方括号/书名号/花括号/尖括号）
// 3. 仅当「 - 后缀」与某个歌手名匹配时剥掉歌手后缀
// 4. 全角转半角、去空白、去掉常见标点
String titleKey(String title, List<String> artists) { ... }
```

**注意顺序**：版本词必须在去括号之前提取，存进 `version_tag`；歌手后缀只在后缀确实匹配歌手名时才剥，避免误伤标题自带分隔符的歌。

### 5.2 示例：同一首歌从两个插件进来

插件 1（酷狗 PM）返回：

```json
{ "id": "abc123", "title": "晴天 - 周杰伦", "artist": "周杰伦",
  "album": "叶惠美", "duration": 269000 }
```

插件 2（QQ PM）返回：

```json
{ "songmid": "xyz789", "name": "晴天", "singer": ["周杰伦"],
  "albumName": "叶惠美", "interval": 269 }
```

归一化结果：

| 字段 | 插件 1 | 插件 2 |
|---|---|---|
| 原始标题 | `晴天 - 周杰伦` | `晴天` |
| 去 ` - 歌手` 后缀 | `晴天` | `晴天` |
| **title_key** | **`晴天`** | **`晴天`** |
| **artist_key** | **`周杰伦`** | **`周杰伦`** |
| **version_tag** | `` | `` |
| duration_ms | 269000 | 269000 |

→ **规则合并命中，合并成一条 Track，两条 TrackSource。**

若插件 2 返回 `晴天 (Live)`：

| 字段 | 插件 1 | 插件 2 |
|---|---|---|
| title_key | `晴天` | `晴天` |
| artist_key | `周杰伦` | `周杰伦` |
| **version_tag** | `` | **`live`** |

→ **版本否决：判为不同，建两条 Track。**

### 5.3 表记录示例

`tracks`：

| id | title | artists | album | duration_ms |
|---|---|---|---|---|
| 1 | 晴天 | `["周杰伦"]` | 叶惠美 | 269000 |

`track_search_keys`：

| track_id | title_key | artist_key | title_first_char | duration_ms | version_tag |
|---|---|---|---|---|---|
| 1 | 晴天 | 周杰伦 | 晴 | 269000 | |

`track_sources`：

| id | track_id | plugin_id | source_key | source_id | match_kind | priority |
|---|---|---|---|---|---|---|
| 1 | 1 | kugou-pm | kg | abc123 | exact | 0 |
| 2 | 1 | qq-pm | tx | xyz789 | rule | 1 |

`track_variants`：

| id | source_pk | quality_key | bitrate | sample_rate | bit_depth | format |
|---|---|---|---|---|---|---|
| 1 | 1 | 128k | 128000 | | | mp3 |
| 2 | 1 | 320k | 320000 | | | mp3 |
| 3 | 1 | flac | | 44100 | 16 | flac |
| 4 | 2 | 128k | 128000 | | | m4a |
| 5 | 2 | 320k | 320000 | | | m4a |
| 6 | 2 | flac | | 44100 | 16 | flac |

---

## 6. 播放路径改造

### 6.1 选源顺序

```
1. 按 Track.trackSources 顺序逐个尝试：跳过插件不存在/禁用/禁用取链/不支持取链的来源
2. 全部来源失败 → 条目自带直链
3. 仍有 sourceKey → 按兜底链在同音源其它插件间跨插件兜底（受熔断与总预算约束）
4. 全部失败 → 报错「无法获取有效的播放链接」
```

`TrackSource` 当前没有 `state` 枚举，来源有效性在取链时按插件记录实时判断，
而不是预先落库或预计算。

### 6.2 切换来源

`switchSource(track, identity)`（`player_actions.dart`）：

1. 更新 `track_sources.priority`（选中的置 0，其余顺延，`TrackLibraryRepository.selectSource`）；
2. 失效新旧来源的链接缓存（`MediaLinkCache.remove`）与音频缓存（`proxy.evictAudio`）；
3. 用更新后的曲目 `safePlay` 重播。

当前切换来源**不清理歌词缓存**（歌词缓存键由插件/曲目/来源/版本决定，见 `PluginContentService._lyricKeyOf`）。

### 6.3 缓存键必须带来源

现有 `mediaKey`（`source_resolver.dart`）是
`pluginId:id:artist:quality`，改后从 `TrackSource` 取值：

```
cacheKey = '<#本地id 或来源 identity>:<来源 identity>:<quality>'
```

其中 `quality` 优先取插件实际返回的档位（降级时用实际档位，不与请求档位混用），
无实际档位时用请求档位；不再拼歌手名等展示字段。

**不能只用 `Track.id`**：同一首歌不同来源的音质、文件、失效时间都不同，
共用缓存会放错版本。

### 6.5 播放路径与队列关联

- 入队（`playFromList` / `shufflePlay` / `enqueue` / `playNext`）后调用
  `QueueLibraryLinker.link`：按来源 identity 查本地媒体库，命中则用库实体替换；
  未命中保留 `id = null`。
- 播放当前曲目时若 `id == null`，`player_actions.dart` 异步入库（不阻塞播放流程），
  成功后用 `replaceWhere` 回写队列并更新 `nowPlaying`。
- 跨插件兜底成功的新来源由 `SourceResolver` 异步回写到 `track_sources`
  （`appendFallbackSource`，同插件已有来源不重复写）。
- 所有「是否同一首歌」的比较用 `Track.identity`，不用 `Track.id`。

### 6.4 档位与用户偏好

用户偏好 `AudioQuality`（low/standard/high/lossless）映射到 `qualityKey`
后，取链时经 `QualityDowngradePlan` 按降级顺序逐档请求：

```
lossless → flac24bit → flac → 320k → 128k
high     → flac → 320k → 128k
standard → 320k → 128k
low      → 128k
```

`variants` 为空表示该来源不声明档位（大多数 MF/LX 插件），此时直接按用户
偏好调 `getMediaSource(item, quality)`，不伪造 variant。`pickVariant` 目前只在模型层定义并经单测覆盖，播放取链实际走 `QualityDowngradePlan` 循环。

---

## 7. 来源有效性

### 7.1 当前实现（按插件记录实时判断）

当前**没有** `SourceState` 枚举，也不落库来源状态。取链时（`SourceResolver.resolve`）
按 `Track.trackSources` 顺序遍历，每个来源实时检查插件记录：

- 插件不存在 → 跳过；
- 插件禁用（`enabled == false`）→ 跳过；
- 插件禁用取链（`disableResolve`）或不支持取链（`canProvideMediaSource == false`）→ 跳过；
- 否则尝试取链；插件恢复/重新安装后自然恢复可用，无需清理状态字段。

### 7.2 清理策略

| 状态 | 策略 |
|---|---|
| 插件缺失/禁用 | 取链时跳过该来源；当前不自动清理 `track_sources` 行 |
| 插件更新后 sourceKey 变化 | 取链时该来源找不到对应插件/能力，跳过并继续其它来源 |

---

## 8. 备份改造

`BackupRepository` 已改为按 section 从 drift 导出/导入（`library_backup_sections.dart`）：

- **备份包格式**：zip，按 section 分文件；`BackupManifest.currentFormat = 4`，其他版本 zip 包直接拒绝；旧版单 JSON 包（format 1）仍由 `BackupArchive.decodeLegacyJson` 兼容识别。
- **范围**：设置 / 媒体库 / 收藏 / 播放记录 / 插件 / 播放队列 / 自定义字体。收藏、播放记录、
  播放队列勾选时强制联动媒体库（`requiresLibrary`）。
- **全量语义**：勾选即全量导出；恢复时清空本地对应表后按备份里的数字 `tracks.id` 原样写回；
  未勾选的范围清空本地数据（`settings` 除外，保留本地 `webdav` 配置；`plugins` 只清表、`font` 清空 `fonts/`）。
  不按 identity 匹配、不做增量合并。
- **快照回滚**：恢复前把将被覆盖的本地数据导出到 `backup_restore_tmp/`（库内 section 汇总成 `library.json`，
  字体与插件 KV 目录各自复制），写失败时只回滚失败项。
- **播放快照**：导出/导入为 `playback.json`（形状保持 `PlaybackSnapshot.toJson()`），实际落库走 `playback_queue` / `playback_cursors`，导入时还会同步写一行 `snapshots(kind='playback')` 供旧版本读取。
- **`auth` 仍要剔除**（见 `docs/pitfalls.md` 第 12 条）；开启 `includeCredentials` 时保留。

---

## 9. 明确不迁移的部分

| 内容 | 结论 | 原因 |
|---|---|---|
| `settings.json` | 保留 | 24 个读多写少的小标量；`patch` + 重试 + `suspendWrites` + `resumeAndReload` 语义已自洽 |
| `PluginStorage` KV | 保留 | worker Isolate 内**同步**桥（`plugin_worker.dart:360`），drift 是异步 API；且每插件独立文件是沙箱的一部分 |
| `MediaLinkCache` | 保留 | 2 秒防抖 + 无 TTL + 进程退出 `flushNow`，进库无收益 |
| `fonts/` | 保留 | 字体二进制进 BLOB 会让备份包和迁移都变重 |
| `window_state.json` | 保留 | 非用户数据 |
| `Comment` / `LyricDoc` / `MediaSource` / `MediaItem` / `PlayMode` | 不建表 | 内存模型，建表等于让兼容层感知持久化 |

---

## 10. 实施顺序

| 阶段 | 内容 | 可独立验证 |
|---|---|---|
| **阶段 1** | `track_matcher.dart` 纯函数（归一化 / 版本否决 / 规则合并 / 打分）+ 单测 | 是，不依赖 drift |
| **阶段 2** | `TrackSource` / `TrackVariant` 模型 + `Track` 兼容 getter；`track_adapter` 只读写新结构 | 是，现有 63 个测试全绿 |
| **阶段 3** | 引入 drift + 建库（schema v5；旧 JSON 迁移与救援路径已移除） | 是 |
| **阶段 4** | `TrackLibraryRepository`（入库事务 + 内存索引 + 四级匹配） | 是 |
| **阶段 5** | 播放路径改用 `TrackSource` 选源；切换来源 UI | 是 |
| **阶段 6** | `BackupRepository` 改按 section 从库导出/导入，全量语义 + 数字 id | 是 |

**依赖关系**：阶段 1 独立可先做；阶段 2 不依赖 drift；阶段 3~6 顺序执行。
每阶段 `flutter analyze` + `flutter test` 必须全绿再进入下一阶段。

### 升级迁移策略（2026-12-15 起）

- **不兼容旧版数据格式**：不再读取旧 `favorites.json` / `history.json` /
  `plugins.json` / `playback_state.json`，`json_to_sqlite_migrator.dart` 与
  `legacy_json_rescue.dart` 已删除。
- **库内升级只丢弃不符合新结构的数据**（v4→v5）：`library_entries` 的收藏行迁入
  `favorites`；旧 history 行、`listening_stats` 桶丢弃；`playback_queue` 逐条校验
  `trackJson`（必须带 `trackSources` 且 `id` 为 null 或整数），合法的保留；
  `tracks`、`track_sources`、`plugins` 等原样保留。
- **备份包兼容**：zip 清单必须为 format 4；非 zip 的旧版单 JSON 包（format 1）仍可解码并转换（字体 base64 转二进制、其余 section 保持原样），format 高于 1 的旧包拒绝。

---

## 11. 待定事项

| 事项 | 说明 | 建议 |
|---|---|---|
| 来源状态清理 | 插件缺失/禁用时取链跳过，但 `track_sources` 不自动清理 | 暂不做自动清理，后续再议 |
| 疑似合并（0.6~0.9）的 UI | 是否展示「可能是同一首歌」入口 | 当前只返回 reason，未持久化疑似标记 |
| 跨 `sourceKey` 冲突告警 | 同一 `(sourceKey, sourceId)` 被不同插件写入 | 目前未单独记 warning，按 id 升序取第一条归属 |
| `version_tag` 词表 | 需要覆盖多少种版本词 | 先覆盖常见 8 类，按实际数据扩充 |

---

## 12. 与 Spotube 的对照

| 维度 | Spotube | Pomelo（本方案） |
|---|---|---|
| 同一首歌的键 | 元数据插件的稳定 id | 本地 id + `identity` getter |
| 元数据 / 播放 | 拆成两类插件 | 插件为一体机，靠「一个 Track 多来源」 |
| 跨来源匹配 | 不匹配（id 天然同一） | 精确（同 sourceKey）→ 规则 → 打分 → 新建 |
| 打分目的 | 从搜索结果挑候选 | 合并实体（因此阈值更高 + 版本否决） |
| 源 id 隔离 | `PluginTaggedAudioSource.pluginId` 标签 | `TrackSource.pluginId` + 缓存键带来源 |
| 切换源 | 同插件内选候选 | 跨来源切换，清缓存后重播 |
