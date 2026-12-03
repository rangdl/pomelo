# 库、插件能力与本地音乐库 · 总体方案（2026-12-03）

> 状态：方案待评审，尚未实现。
> 基线：`main` @ `b1aa577`（分页状态机重构已合入）。
> 相关文档：[ARCHITECTURE.md](../ARCHITECTURE.md)、[plugin-format.md](plugin-format.md)、[webdav-backup-plan.md](webdav-backup-plan.md)。

---

## 0. 已确认决策

| # | 议题 | 结论 |
|---|---|---|
| 1 | 本地存储 | **SQLite + drift**（含 `sqlite3_flutter_libs`），WAL 模式 |
| 2 | 备份加密 | 提供**密码设置项**，用户可选；密码走 `flutter_secure_storage` |
| 3 | 备份中的 `raw` | **用户可选**是否包含（默认不含） |
| 4 | 同一首歌的匹配规则 | **待定**，见 §9.1；本文档先按可替换接口设计 |
| 5 | MusicFree / LX 降级 | 明确只为 PM 插件实现新能力，其它格式纯本地，可接受 |
| 6 | 工作区 | 已提交 `b1aa577`，基线干净 |

新增需求（本轮追加）：

- 支持本地音乐库；
- 支持**边听边存**，开关打开后缓存完成即**自动入库**为本地音乐；
- 支持把 **WebDAV 目录选作本地库**，边听边存也能落到 WebDAV 库。

---

## 1. 需求清单与分类

| # | 需求 | 分类 | 难度 | 依赖 |
|---|---|---|---|---|
| 4 | 导航「我的」→「库」 | UI 文案 | S | 无 |
| 1 | 进度上报（有声书） | 插件能力（扩展现有 `reportPlay`） | S | P1 |
| 2 | 历史查询 + 多平台合并 + 合并设置项 | 存储 + 模型 | L | P0、P1 |
| 3 | 收藏（本地 + 平台同步） | 插件能力 + 存储 | M | P0、P5 |
| 5 | 跳过片头片尾（全局 + 每曲） | 播放层 | S～M | P0 |
| 6 | 本地音乐库 | 新 feature | L | P0 |
| 7 | 缓存写入音乐标签 | 原生依赖 | L（风险 XL） | P6 |
| 8 | WebDAV 自动备份 + 首次合并 | 备份 | L | P0、P2 |
| 9 | 歌单创建/修改（插件 + 本地）+ 库内「我的歌单」 | 插件能力 + UI | L | P0、P5 |
| 10 | 歌手/专辑收藏 + 库内展示 | 存储 + UI | M | P0 |
| 11 | 跨平台换源（搜索匹配同名同歌手 + 时长容差） | 播放 | M～L | P1、P3 |
| 12 | 边听边存自动入库 | 播放 + 本地库 | M | P6 |
| 13 | WebDAV 目录作为本地库 | 存储后端抽象 | L | P6、既有 `WebDavClient` |

---

## 2. 插件能力（修正版）

### 2.1 现有能力的准确清单

`capabilities` 白名单 = **14 个标准方法** + **5 个登录方法** + **2 个可选方法**：

- 标准：`search`、`getMediaSource`、`getLyric`、`getMusicInfo`、`getMusicComments`、`getTopLists`、`getTopListDetail`、`getRecommendSheetTags`、`getRecommendSheetsByTag`、`getMusicSheetInfo`、`getArtistWorks`、`getAlbumInfo`、`importMusicSheet`、`importMusicItem`
- 登录：`loginStart`、`loginAction`、`loginPoll`、`loginLogout`、`loginRefresh`
- 可选：`getRecommend`、`reportPlay`

来源：`lib/features/plugins/domain/plugin_definition.dart:9-35`、`lib/features/plugins/runtime/pm_compat.dart:42`、`docs/plugin-format.md` §6。

**不存在**任何收藏、歌单、历史、进度相关方法。上一版方案中列出的 `getFavoriteList` / `createMusicSheet` 等属于拟新增，需按本节流程落地。

### 2.2 新增能力

| 需求 | 做法 | 方法 |
|---|---|---|
| 进度上报 | **扩展** `reportPlay` 的 params，不新增方法（旧插件忽略多余字段，天然向后兼容） | `reportPlay({track, position?, duration?, state?})` |
| 平台播放历史 | 新增可选方法 | `getPlayHistory({page}) → Page<Track>` |
| 平台收藏 | 新增可选方法 | `getFavorites({type, page}) → Page<Track|Album|Artist>`；`setFavorite({item, favorite}) → {}` |
| 平台歌单 | 新增可选方法 | `getUserPlaylists() → Sheet[]`；`getUserPlaylistInfo({playlist, page}) → Page<Track>`；`createPlaylist({title}) → Sheet`；`updatePlaylist({playlist, ops}) → {}` |

`updatePlaylist` 的 `ops` 采用显式操作列表，避免整单覆盖导致并发丢数据：

```ts
type PlaylistOp =
  | { op: 'add'; tracks: Track[] }
  | { op: 'remove'; trackIds: string[] }
  | { op: 'rename'; title: string }
  | { op: 'reorder'; trackIds: string[] };
```

### 2.3 落地检查表（必须 5 处同步，缺一处就会「声明了但调不到」）

| 文件 | 改动 |
|---|---|
| `docs/plugin-format.md` §6 | 方法契约、params/返回、超时表 |
| `lib/features/plugins/domain/plugin_definition.dart` | `kPmOptionalMethods` |
| `lib/features/plugins/runtime/pm_compat.dart` | `optionalMethods` |
| `lib/features/plugins/presentation/plugin_checker.dart` | `kPluginAbilities`（能力页展示） |
| `packages/pomelo-plugin` 模板 + `test/fixtures/pm-fixture.js` | 实现与离线测试 |

### 2.4 规范补充条款（必须先写进 `plugin-format.md`）

> 可选方法可在不升 `apiVersion` 的前提下向后兼容追加；宿主一律按 `capabilities` 探测，未声明即视为不支持。插件不得因宿主传入未知字段而报错。

否则老插件会被 `apiVersion` 校验误伤，或新宿主传 `position` 导致旧插件抛错。

### 2.5 兼容层降级

- MusicFree / LX：以上新能力**一律视为不支持**，UI 入口隐藏，数据只存本地。
- 例外：若 MusicFree 插件的「我喜欢」是一个歌单，`getFavorites` 可选择性映射到 `getUserPlaylists` + `getMusicSheetInfo`；本期不做，留作后续。

---

## 3. 数据层（SQLite + drift）

### 3.1 依赖

当前 `pubspec.yaml` **没有任何 SQLite / drift 依赖**，以下为拟新增（版本号在实现时以 `flutter pub add` 解析结果为准）：

```yaml
dependencies:
  drift: ^2.x
  sqlite3_flutter_libs: ^0.5.x
dev_dependencies:
  drift_dev: ^2.x
  build_runner: ^2.x
```

引入 `build_runner` 是本方案唯一的构建链新增项。接入前需确认：
- `sqlite3_flutter_libs` 在 Windows 产物中正确携带 sqlite3 DLL；
- `flutter analyze` / `flutter test` 在无桌面构建输出的机器上仍可运行（drift 生成代码不依赖原生库，测试用 `NativeDatabase.memory()`）。

### 3.2 连接与 PRAGMA

```dart
NativeDatabase.createInBackground(
  file,
  setup: (db) {
    db.execute('PRAGMA journal_mode=WAL;');
    db.execute('PRAGMA synchronous=NORMAL;');
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('PRAGMA foreign_keys=ON;');
  },
)
```

数据库文件：`appSupport/pomelo.db`。

### 3.3 Schema

核心设计：**把「作品」与「平台来源」拆开**，这是需求 2/3/10/11 合并展示的地基。

```sql
-- 作品：跨平台「同一首」的合并单元
CREATE TABLE works (
  work_key      TEXT PRIMARY KEY,   -- 规范化 title + 歌手集合 + 时长桶
  title         TEXT NOT NULL,
  artists_json  TEXT NOT NULL,
  album         TEXT,
  duration_ms   INTEGER,
  artwork       TEXT,
  updated_at    INTEGER NOT NULL,
  deleted_at    INTEGER,
  device_id     TEXT NOT NULL
);

-- 平台来源：一首作品在各平台的条目
CREATE TABLE track_sources (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  work_key    TEXT NOT NULL REFERENCES works(work_key),
  plugin_id   TEXT NOT NULL,
  source_id   TEXT NOT NULL,
  source_key  TEXT,
  identity    TEXT,
  raw_json    TEXT,                 -- 仅 compat 层读写；备份可选剔除
  updated_at  INTEGER NOT NULL,
  deleted_at  INTEGER,
  device_id   TEXT NOT NULL,
  UNIQUE(plugin_id, source_id, source_key)
);

CREATE TABLE favorites (
  kind         TEXT NOT NULL,       -- track / album / artist
  ref_key      TEXT NOT NULL,       -- work_key 或集合 key
  origin       TEXT NOT NULL,       -- local / plugin:<id>
  payload_json TEXT,
  created_at   INTEGER NOT NULL,
  updated_at   INTEGER NOT NULL,
  deleted_at   INTEGER,
  device_id    TEXT NOT NULL,
  PRIMARY KEY(kind, ref_key, origin)
);

CREATE TABLE history (
  work_key    TEXT NOT NULL,
  played_at   INTEGER NOT NULL,
  progress_ms INTEGER,
  duration_ms INTEGER,
  finished    INTEGER NOT NULL DEFAULT 0,
  updated_at  INTEGER NOT NULL,
  deleted_at  INTEGER,
  device_id   TEXT NOT NULL,
  PRIMARY KEY(work_key, played_at)
);

CREATE TABLE playlists (
  key         TEXT PRIMARY KEY,     -- local:<uuid> / plugin:<pluginId>:<remoteId>
  title       TEXT NOT NULL,
  description TEXT,
  artwork     TEXT,
  origin      TEXT NOT NULL,
  plugin_id   TEXT,
  remote_id   TEXT,
  sort        INTEGER NOT NULL DEFAULT 0,
  updated_at  INTEGER NOT NULL,
  deleted_at  INTEGER,
  device_id   TEXT NOT NULL
);

CREATE TABLE playlist_items (
  playlist_key TEXT NOT NULL REFERENCES playlists(key),
  work_key     TEXT NOT NULL,
  position     INTEGER NOT NULL,
  updated_at   INTEGER NOT NULL,
  deleted_at   INTEGER,
  device_id    TEXT NOT NULL,
  PRIMARY KEY(playlist_key, work_key)
);

CREATE TABLE collections (            -- 收藏的专辑 / 歌手
  kind         TEXT NOT NULL,         -- album / artist
  key          TEXT NOT NULL,
  title        TEXT NOT NULL,
  artwork      TEXT,
  payload_json TEXT,
  plugin_id    TEXT,
  source_id    TEXT,
  updated_at   INTEGER NOT NULL,
  deleted_at   INTEGER,
  device_id    TEXT NOT NULL,
  PRIMARY KEY(kind, key)
);

CREATE TABLE local_files (            -- 本地库条目
  locator      TEXT PRIMARY KEY,      -- local:<绝对路径> / webdav:<path>
  backend      TEXT NOT NULL,         -- file / webdav
  work_key     TEXT,
  title        TEXT NOT NULL,
  artists_json TEXT,
  album        TEXT,
  duration_ms  INTEGER,
  format       TEXT,
  bitrate      TEXT,
  size_bytes   INTEGER,
  mtime        INTEGER,
  artwork      TEXT,
  updated_at   INTEGER NOT NULL,
  deleted_at   INTEGER,
  device_id    TEXT NOT NULL
);

CREATE TABLE play_state (             -- 按曲续播（有声书）
  work_key    TEXT PRIMARY KEY,
  position_ms INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL
);

CREATE INDEX idx_history_played   ON history(played_at DESC);
CREATE INDEX idx_sources_work     ON track_sources(work_key);
CREATE INDEX idx_favorites_kind   ON favorites(kind, updated_at);
CREATE INDEX idx_playlist_items   ON playlist_items(playlist_key, position);
CREATE INDEX idx_local_work       ON local_files(work_key);
```

### 3.4 要点

- `updated_at` / `deleted_at` / `device_id` **每张表都带**，它们是备份合并的协议字段，不是装饰。
- 删除一律写墓碑（`deleted_at`），不物理删除；墓碑保留 30 天后本地真空清理，备份内保留。
- `raw_json` 只允许 `plugins/compat/` 读写，延续现有架构红线（`ARCHITECTURE.md` §6.2）。
- 分页一律 keyset（`played_at < ?`），不用 `OFFSET`。
- `work_key` 与现有 `Track.identity`（平台内唯一键）**语义分开**，不复用。

### 3.5 Repository 层

新增 `lib/features/library/data/`：

| 文件 | 职责 |
|---|---|
| `app_database.dart` | drift 数据库定义 |
| `library_repository.dart` | 收藏/历史/歌单/集合的读写门面，全部返回 `Stream`（配合 drift `watch()`） |
| `local_library_repository.dart` | 本地库条目 CRUD + 扫描 |
| `storage_backend.dart` | 见 §7.3，`file` / `webdav` 两种后端 |
| `migration.dart` | JSON → SQLite 一次性迁移 |

`lib/features/plugins/presentation/library_providers.dart` 改为 watch repository 的流；现有 `FavoritesNotifier` / `HistoryNotifier` 的对外接口保持不变，页面无需改。

### 3.6 JSON 迁移

启动时若发现 `history.json` / `favorites.json`：

1. 逐条转换为 `works` + `track_sources` + `favorites` / `history`；
2. 导入成功后重命名为 `*.migrated`（**不删除**）；
3. 任一条失败不中断整体，记录日志并在设置页显示「有 N 条旧数据未能迁移」。

---

## 4. 模型扩展

`lib/shared/models/track.dart` 新增（现有字段语义不变）：

```dart
final String? workKey;             // 跨平台合并键
final List<TrackSource> sources;   // 该作品在各平台的来源
final TrackProgress? progress;     // 续播进度
```

```dart
class TrackSource {                // 只由 compat 层构造与还原
  final String pluginId;
  final String id;
  final String? sourceKey;
  final String? identity;
  final Map<String, Object?> raw;
}
```

`MediaItem` 增加 `workKey` / `sources`，供专辑/歌手收藏合并。

`trackToJson` / `trackFromJson` 需兼容旧数据：缺少新字段时走默认值。

---

## 5. 备份（重设计）

### 5.1 原则

**SQLite 文件本身不上传**，上传逻辑快照。原因：`.db` 有 WAL/shm 伴生文件、需 checkpoint、跨版本 schema 不兼容、无法按 section 恢复、无法记录级合并。

沿用现有单文件上传路径（`BackupService` 的临时名 + MOVE 原子替换）。

### 5.2 格式 v2

```json
{
  "manifest": {
    "schemaVersion": 2,
    "appVersion": "0.3.0+30",
    "deviceId": "uuid",
    "createdAt": 1733,
    "encrypted": true,
    "includeRaw": false,
    "sections": ["settings", "favorites", "history", "playlists", "collections", "localFiles"]
  },
  "sections": {
    "history": [
      { "key": "...", "updatedAt": 1, "deletedAt": null, "deviceId": "...", "data": {} }
    ]
  }
}
```

- 记录级 `key` + `updatedAt` + `deletedAt` + `deviceId`，是合并的全部输入。
- **`raw_json` 默认剔除**：恢复后靠 `plugin_id/source_id/source_key` 重新取链。用户可在备份设置里勾选「包含插件原始数据」。
- `settings` 同样拆成 `key → {value, updatedAt}` 记录，按 key 合并；否则新设备默认值会覆盖旧设备设置。
- 文件经 gzip 压缩后再上传；加密开启时先压缩后加密。

### 5.3 加密

- 设置项：备份密码（`flutter_secure_storage` 保存，`settings.json` 只存 `encrypted: true`）。
- 算法：AES-256-GCM，密钥由 `PBKDF2-HMAC-SHA256(password, salt, 200_000)` 派生；`salt` / `nonce` 放包内明文头。
- 正确性校验靠 GCM tag；密码错误时直接报「密码不正确」，不做任何部分解密。
- 未设密码时不加密（保持旧行为），设置页明确提示风险。

### 5.4 合并算法

同一个函数同时服务「首次启动拉取」与「手动恢复」：

```
for remote in section:
  local = db.find(key)
  if remote.deletedAt != null:
      if local == null or remote.deletedAt > local.updatedAt: 写墓碑
      continue
  if local == null: insert
  else if remote.updatedAt > local.updatedAt: overwrite
  else if remote.updatedAt == local.updatedAt && remote.deviceId > local.deviceId:
      overwrite   // 破平局，保证两端结果一致
```

- 歌单条目按 `(playlist_key, work_key)` 逐条合并，不整单覆盖——两端各加一首不会互相抹掉。
- `schemaVersion: 1` 的旧包走现有整文件覆盖逻辑，并提示「旧格式，将覆盖本地」。

### 5.5 首次启动自动拉取

顺序必须是：**打开 DB → 拉远端 manifest → 合并 → 再渲染 UI**，避免列表闪一下变样。

- 本地库为空：直接导入，不弹窗。
- 本地有数据且远端也有：默认合并，用 `showAppConfirm` 给「仅保留本地」出口。
- 无网络/失败：**静默跳过，不阻塞启动**。

### 5.6 自动备份触发

- repository 每次写操作后置 `dirty` 标记（内存态，不落盘）。
- debounce **5 分钟**，或应用进入后台时立即触发；同一时刻只允许一个备份任务。
- 失败指数退避，遵守 `WebDavClient` 已有的坚果云限流（580 次/30 分钟）。
- 设置页显示「上次备份时间 / 最近一次失败原因」。
- 挂在**数据层**，不监听 UI 事件，否则后台播放产生的历史不会触发。

### 5.7 何时改增量

先做全量逻辑快照。1 万首去 `raw` 后约 1MB、gzip 后 300KB 量级。到十万级或用户抱怨慢时，再升级为 `snapshot.json.gz` + `changes/<deviceId>/<ts>.jsonl.gz`。

---

## 6. 本地音乐库

### 6.1 范围

- 选择本地目录 → 扫描音频文件 → 读取标签 → 写入 `local_files`。
- 本地曲目在库页「本地音乐」中展示，可播放、收藏、加入歌单。
- 播放本地文件不走取链与代理远端逻辑，直接 `file://`（Windows/Linux）或 content URI（Android SAF）。

### 6.2 平台差异

| 平台 | 目录访问 | 说明 |
|---|---|---|
| Windows | 路径 | `file_selector` 的 `getDirectoryPath()` 直接可用 |
| iOS | 路径 | 应用沙盒内目录；外部文件需走「文件」App 导入 |
| Android | SAF | `file_selector` 的目录选择受限，需 `ACTION_OPEN_DOCUMENT_TREE` + 持久化 URI 权限；`dart:io` 无法直接按路径读 |

Android 是本需求的主要风险点，见 §9.4。

### 6.3 标签读取

本地库条目需要读取 title/artist/album/duration/封面。**选型尚未验证**，候选：

- 纯 Dart 读取库（如 `audio_metadata_reader` 一类）：无原生构建、三端一致，需先确认其在 pub.dev 的实际状态与维护情况；
- 原生 `taglib` 系：读写都能覆盖，但 Windows 打包与三端一致性成本更高。

选型前需做 spike，验证 mp3 / flac / m4a 的读取，以及 Windows 长路径。**本方案暂不锁定具体库名**，实现时以 spike 结果为准并回写到本节。

### 6.4 扫描与增量

- 首次全量扫描，之后按 `mtime` + `size` 做增量。
- 扫描在独立 isolate 中执行，进度通过 Stream 上报到 UI。
- 文件消失 → 写 `deleted_at`，不物理删除记录。

---

## 7. 边听边存与 WebDAV 本地库

### 7.1 边听边存自动入库（需求 12）

现有代理已把完整音频写入 `media_cache/audio/<hash>.audio`（`media_proxy_server.dart:584`），完成时机可挂在 `onCacheHit(cacheKey, MediaCacheHit.file)`（`:558`、`:759`）。

设计：

```
设置项「边听边存」：
  - 关闭（默认，保持现状）
  - 开启：缓存完成后自动复制到本地音乐库
新增设置项「边听边存目标」：本地目录 / WebDAV 目录
```

处理流程（缓存完成回调内触发，异步不阻塞播放）：

1. 由 `cacheKey` 反查 `Track`（代理已保存 `_tracks`）；
2. 确定目标后端与文件名：`<歌手> - <歌名>.<ext>`，非法字符替换，重名追加 `(1)`；
3. 复制（本地）或上传（WebDAV）到目标目录；
4. 成功后写入 `local_files`，`backend` 记为 `file` / `webdav`；
5. 失败只写日志，不删除缓存，下次重试由用户手动触发。

注意：缓存文件是匿名 `.audio` 没有真实扩展名，写入本地库时必须按 `Track.format` 推断扩展名，否则标签读取与外部播放器都会失败。

### 7.2 是否保留缓存副本

提供设置项「入库后保留缓存」：
- 保留（默认）：本地库与缓存各一份，离线播放不走网络；
- 不保留：入库后删除缓存，节省空间。

### 7.3 存储后端抽象（需求 6 + 13）

```dart
abstract class LibraryBackend {
  String get id;                          // file / webdav
  Future<List<RemoteEntry>> list(String path);
  Future<List<int>> read(String path);
  Future<void> write(String path, List<int> bytes);
  Future<void> delete(String path);
  Future<bool> exists(String path);
}
```

- `FileBackend`：`dart:io` 实现。
- `WebDavBackend`：复用现有 `WebDavClient`（`upload` / `download` / `exists` / `_deleteQuietly`），并新增 `list`。当前 `WebDavClient` 只在 `ping` / `exists` 里用过 `PROPFIND`（Depth 0，判断存在），**没有 Depth 1 的目录列举与 XML 解析**，需要新增并补测试（`webdav_client.dart:206`、`:369`）。
- WebDAV 作为本地库时，**全量扫描代价高**（每次 PROPFIND + 逐文件下载读标签），采用：
  - 只存文件名 + 大小 + mtime，标签在首次播放时补读；
  - 列表结果缓存在 `local_files`，24 小时或手动刷新时重新 PROPFIND；
  - 播放时按需下载到缓存目录再播放（不整库下载）。

### 7.4 WebDAV 库与备份目录的关系

两者可指向同一 WebDAV 服务器，但**必须不同目录**：

- 备份目录：`Pomelo/backups/`
- 音乐库目录：用户自选，建议 `Pomelo/music/`

设置页在选择 WebDAV 音乐库时检测是否与备份目录重叠，重叠则拒绝并提示。自动备份**不包含** `local_files` 中 `backend=webdav` 的二进制内容，只备份索引。

---

## 8. 播放层改动

### 8.1 进度上报（需求 1）

- 在 `AudioPlayerService.positionStream` 上节流：**每 10 秒 / 播放态变化 / 暂停 / 停止** 触发一次。
- 只对声明了 `reportPlay` 的 PM 插件调用；失败静默（沿用 `player_actions.dart:454` 的写法）。
- 同时写入 `play_state` 表，供续播使用。
- 有声书场景：`history` 记录带 `progress_ms`，库页历史条目显示「已听 45%」。

### 8.2 跳过片头片尾（需求 5）

- 设置项：跳过片头秒数、跳过片尾秒数、生效范围（全部 / 仅有声书与播客 / 关闭）。
- 播放开始 `open` 成功后 seek 到片头结束点；position 到达「时长 − 片尾」时自动下一首。
- 每曲覆盖值存 `play_state` 或 `local_files` 的扩展字段，实现「仅对某本书生效」。
- 必须与续播进度协调：续播位置优先于片头跳过，否则用户永远听不到开头。

### 8.3 跨平台换源（需求 11）

新增 `lib/features/playback/domain/cross_source_resolver.dart`：

1. 现有同源兜底（`fallbackCandidates`）全部失败后触发；
2. 并发调用其它插件 `search(music, "<歌名> <歌手>")`，复用 `CircuitBreaker` 与超时；
3. 匹配：歌名规范化（去括号/feat/全半角）+ 歌手集合有交集 + 时长差在容差内（**阈值待定，见 §9.1**）；
4. 命中写入 `Track.sources`，播放页展示「已从 X 平台换源」，可手动切换；
5. 设置项控制是否自动换源（默认关闭）。

---

## 9. 待定与风险

### 9.1 `work_key` 匹配规则（用户待定）

当前候选方案：

```
规范化歌名（小写、去括号内容、去 feat./ft.、全角转半角、去标点）
AND 歌手集合有交集（规范化后）
AND |时长差| ≤ 阈值（建议 5 秒）
```

该规则同时决定「历史合并」「收藏合并」「跨平台换源」三处的误判率。阈值过松会把翻唱/现场版合并成一首，过紧则同一首歌不同平台对不上。**需用户确定后固化为常量并写入文档。**

### 9.2 写标签（需求 7）风险最高

- 现有缓存是匿名 `.audio` 文件，没有真实容器后缀，写标签前必须先确定格式。
- 读取与写入可能需要两个不同的库（纯 Dart 多为只读，写标签多为原生 `taglib` 系），Windows 支持均需验证。
- **建议 P7 先做半天 spike**，验证 Android/iOS/Windows 三端能否读写 mp3/flac/m4a；不通过则降级为「规范化文件命名 + sidecar 封面/歌词」。

### 9.3 WebDAV 作为本地库的体验代价

- 每次播放需先下载，首播延迟明显；
- 目录列举受服务器限流影响；
- 断网时整个 WebDAV 库不可用。

建议在设置页明确说明，并默认把 WebDAV 库作为「只读扩展库」，写入（边听边存）需用户显式开启。

### 9.4 Android SAF

- `file_selector` 在 Android 上的目录选择支持有限，可能需要引入 `shared_storage` 或自行写 MethodChannel；
- 持久化 URI 权限需要 `takePersistableUriPermission`；
- 若成本过高，首版 Android 只支持应用私有目录 + 系统「文件」导入，外部目录扫描延后。

### 9.5 其它

- 备份加密密码忘记后无法恢复，设置页必须提示。
- 自动备份与手动恢复同时进行时需互斥，避免互相覆盖。
- `sqlite3_flutter_libs` 在 Windows 需要随包分发 DLL，需验证打包产物。

---

## 10. 阶段划分

| 阶段 | 内容 | 交付物 | 依赖 |
|---|---|---|---|
| **P0** | drift 接入 + 全套 schema + repository + JSON 迁移；`library_providers` 改流 | 数据层可用，现有行为不变 | 无 |
| **P1** | `Track` 加 `workKey`/`sources`/`progress`；compat 生成与还原；`work_key` 规则实现（规则待定） | 模型层就绪 | P0、§9.1 |
| **P2** | 备份 v2 格式 + 合并函数 + 加密 + 首次启动拉取 + 自动备份 | 备份可用 | P0 |
| **P3** | 进度上报（扩 `reportPlay`）+ 续播 + 跨平台换源 | 播放体验 | P1 |
| **P4** | 导航「我的」→「库」+ 库页 Tab 重构（收藏/历史/我的歌单/专辑/歌手/本地音乐） | UI 主体 | P0/P1 |
| **P5** | 插件新方法（历史/收藏/歌单）+ 本地歌单 CRUD + 专辑歌手收藏 | 能力闭环 | P2/P4 |
| **P6** | 本地音乐库（扫描/标签/播放）+ 边听边存入库 + `LibraryBackend` 抽象 | 本地库 | P0 |
| **P7** | WebDAV 目录作为本地库 + 跳过片头片尾 | 扩展库 | P6 |
| **P8** | 缓存写标签（先 spike） | 标签 | P6 |

P0～P2 是硬地基，P3 起才动用户可见功能。

---

## 11. 验收要点

- P0：`flutter analyze` 零 issue；旧 `history.json`/`favorites.json` 迁移后条目数一致；收藏/历史行为不变。
- P1：同一首歌在两个插件下 `workKey` 相同；不同歌不会误合并（用固定用例集验证）。
- P2：旧 v1 备份包仍能恢复；两端同时修改同一条记录，合并结果一致；密码错误时不产生半还原数据。
- P3：进度上报有日志可核查；换源命中结果在播放页可见；未开启自动换源时不发额外请求。
- P4：窄屏/宽屏导航形态都正确；库页六个 Tab 均可用。
- P5：未实现新能力的插件入口全部隐藏；插件歌单与本地歌单在「我的歌单」中分组正确。
- P6：扫描 1000 首可中断、可续；边听边存入库文件可被外部播放器识别。
- P7：WebDAV 库断网时给出明确提示，不白屏；片头片尾跳过后续播位置正确。
- P8：spike 报告先行，未通过不进入实现。

---

## 12. 文档同步清单

实现过程中必须同步更新：

- `ARCHITECTURE.md`：新增 §「本地库与存储」（SQLite、repository 分层、后端抽象）。
- `docs/plugin-format.md`：新方法契约 + 向后兼容条款。
- `docs/webdav-backup-plan.md`：标注为已过时，指向本文档 §5。
- `ARCHITECTURE.md` §2.3 路由：库页 Tab 结构变化。
- `AGENTS.md`：新增「新增插件能力必须同步 5 处」的检查项。
