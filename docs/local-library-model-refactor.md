# 本地库数据模型与流程改造方案

> 状态：**方案稿，待评审**（2026-12-18）
> 前置：[lekis-gap-analysis.md](lekis-gap-analysis.md)（差距清单）、[local-library-plan.md](local-library-plan.md)（旧模型，改造后废弃）
> 目标：从架构层面重建媒体库——**规范实体模型 + 统一的入库管线 + 两类来源（插件 / 文件协议）各走自己的接入层**。不把 Plex/Navidrome/Jellyfin/Emby 做成宿主内置来源，而是在插件协议规范里补能力；本地目录与 SMB/WebDAV/NFS/SFTP 是文件协议，由宿主内置的文件源层处理。

## 0. 结论先行

来源只有两类，各归其位：

| 来源 | 归哪一层 | 形态 |
|---|---|---|
| 插件（PM / MusicFree / LX） | **插件协议** | 一个协议、一个运行时。在线音源插件与媒体服务器插件（Plex / Navidrome / Jellyfin / Emby）同属这一类，区别只在声明的能力组合；宿主不内置任何平台知识 |
| 本地目录 / SMB / WebDAV / NFS / SFTP | **宿主内置文件源层** | 文件协议，不是平台知识；宿主用统一的 `FileSource` 抽象（path + 文件元数据 + Range 读取），由内置代码实现 |

在线音源插件（现有 MusicFree / LX / PM 插件）行为不变；媒体服务器插件只是在同一协议上声明新增的 `library` 能力。

数据模型只分两条来源通道，都汇入同一张 `track_sources`：

```
track_sources
  ├── origin_kind = 'plugin'  → provider 是插件（plugin_id），带 external_id + payload_json
  └── origin_kind = 'file'    → provider 是文件源（file_source_id），带 file_id（+ CUE 区间）
```

改造内容：

1. **插件协议扩展（PM 规范升版）**：在现有插件协议上新增 `library` 能力（**当前只做读取**：库发现、曲目分页、专辑封面、歌单读取）与 `getLibraryRoots / getLibraryTracks / getLibraryAlbumArtwork / getLibraryPlaylists / getLibraryPlaylist` 方法；播放仍统一走现有 `getMediaSource`（返回值补可选 `expiresAt`）；Plex/Navidrome/Jellyfin/Emby 作为普通插件实现，宿主零平台知识。**写操作与行为上报列入未来计划**（见 §1.2.3）。
2. **文件源层（宿主内置）**：新增 `file_sources`（local / smb / webdav / nfs / sftp 配置）与 `files`（文件清单），新增 `FileSource` 接口与实现；扫描、Range 读取、标签读取在宿主内完成。
3. **规范媒体库模型**：`tracks` 只存曲目自身字段，`artists` / `albums` / `genres` / `artworks` 拆实体表；`track_sources` 统一两种来源；`lyrics`、`track_user_state`、`playlists` 落库。
4. **统一入库管线**：两类来源都先归一为 `LibraryItem`（统一字段），再走同一套「实体解析 → 匹配 → 事务落库」，幂等可重跑。
5. **统一播放解析**：`SourceResolver` 按 `track_sources` 选源；`plugin` 来源调插件取链，`file` 来源走文件源 Range 读取；兜底规则不变。

**一次性迁移 v6 → v7**：旧 `tracks` / `track_sources` / `track_variants` / `favorites` 等按新结构重建并 DROP 旧表，不做双写与旧结构兼容；备份 format 4 → 5。

---

## 1. 两类来源的边界与集成方式

### 1.1 为什么这样分

- **插件（在线音源与媒体服务器同属一类）**：媒体服务器（Plex / Navidrome / Jellyfin / Emby）有账号鉴权、协议 API、库结构（库/专辑/艺人）、服务端转码/直链、按需搜索——这些都是**平台协议**，和 MusicFree 插件做「在线音源」是同一性质。按现有架构硬规则（宿主零平台知识，平台相关内容全部来自插件），它们应当是插件；只需在 PM 规范里补「媒体库」能力，宿主保持通用。两者不是两种上游，只是能力组合不同：在线音源声明 `search` / `playback` / `lyric`，媒体服务器额外声明 `library`。
- **文件协议（本地目录 / SMB / WebDAV / NFS / SFTP）**：它们不是内容平台，而是**存储访问协议**，所有文件源共享同一套逻辑：列目录、读文件元数据（size/mtime）、按字节 Range 读取、读取音频标签。把这套抽象成宿主内置的 `FileSource`，上层（扫描器、标签读取、代理 Range 流）只依赖接口；具体协议各一个实现。

### 1.2 插件协议扩展（PM 规范 apiVersion 2.0.0 → 2.1.0）

在 `packages/pomelo-plugin/docs/plugin-format.md` 增加：

#### 1.2.1 插件能力分类

现有 13 个能力组加新增的 `library`，按宿主用途归入 6 个能力域。**能力域只用于文档组织与安装预览展示，不进入数据模型；宿主不按插件类型分支，只看插件声明了哪些能力、导出了哪些方法。**

| 能力域 | 能力组 | 方法 | 宿主用途 |
|---|---|---|---|
| 内容发现与浏览 | `search` | `search` | 搜索曲目/歌单/艺人/专辑/歌词版本 |
| | `toplist` | `getTopLists` / `getTopListDetail` | 榜单列表与榜单曲目 |
| | `sheet` | `getRecommendSheetTags` / `getRecommendSheetsByTag` / `getMusicSheetInfo` | 推荐歌单与歌单详情 |
| | `recommend` | `getRecommend` | 首页推荐位 |
| | `artist` | `getArtistWorks` | 艺人作品 |
| | `album` | `getAlbumInfo` | 专辑详情与曲目 |
| | `library`（新增） | `getLibraryRoots` / `getLibraryTracks` / `getLibraryAlbumArtwork` / `getLibraryPlaylists` / `getLibraryPlaylist` | 浏览/同步插件所连的媒体库（当前只读） |
| 曲目详情与附加内容 | `trackInfo` | `getMusicInfo` | 单曲详情补充 |
| | `comment` | `getMusicComments` | 评论列表 |
| | `lyric` | `getLyric` | 歌词（含逐字/译文/候选） |
| 播放 | `playback` | `getMediaSource` | 按曲目换取播放地址 |
| 导入 | `import` | `importMusicSheet` / `importMusicItem` | 从外部链接导入歌单/单曲 |
| 账号 | `login` | `loginStart` / `loginAction` / `loginPoll` / `loginLogout` / `loginRefresh` | 登录、刷新、登出 |
| 行为上报（未来） | `report` | `reportPlay` | 播放行为回传（默认关闭，方法粒度开关，见 §1.2.3） |

宿主规则：

- 一个插件可以同时声明任意能力组合（如 `['search', 'library', 'playback', 'lyric']`）；宿主声明了就调用，不区分「在线音源插件」「媒体服务器插件」。
- 媒体服务器（Plex / Navidrome / Jellyfin / Emby）就是声明了 `library` 的普通插件，宿主零平台知识。
- 现有 13 个能力组名称与校验规则不变；只新增 `library` 能力组。

#### 1.2.2 新增 `library` 能力（只读）

当前只做读取，方法与 lekis 的 `MediaServer` trait 对齐：

| 方法 | params | 返回 | 说明 |
|---|---|---|---|
| `getLibraryRoots` | `{}` | `LibraryRoot[]` | 发现库（Plex 按音乐 section 返回；其他服务器返回单个根）；同时充当连通性/凭据检查 |
| `getLibraryTracks` | `{ rootId?, page, since? }` | `Page<Track>` | 分页拉取曲目；`since`（Unix 毫秒）用于增量，服务器不支持则忽略、全量返回 |
| `getLibraryAlbumArtwork` | `{ albumId }` | `{ url, headers?, expiresAt? } \| null` | 专辑封面地址（带鉴权头）；宿主代理下载并缓存 |
| `getLibraryPlaylists` | `{}` | `LibraryPlaylist[]` | 拉取服务器歌单摘要（只读） |
| `getLibraryPlaylist` | `{ playlistId, page? }` | `Page<Track>` | 拉取服务器歌单曲目（只读） |

实体扩展（沿用现有 `Track` / `Album` / `Artist` 结构，只加可选字段）：

```ts
type LibraryRoot = { id: string; name: string; type?: 'music' };

type LibraryPlaylist = {
  id: string;
  name: string;
  comment?: string;
  trackCount?: number;
};

// Track 增加可选字段（服务器元数据；在线音源可不填）：
// albumId / trackNo / discNo / year / albumArtist / composer / lyricist
// 插件私域数据继续在 TrackSource.raw（如 Plex ratingKey、Jellyfin Id），
// 宿主以 trackPayload 回传给插件；Track 本身不承载插件契约字段。
```

**与现有协议的关系**：

- **播放不新增方法**：媒体服务器插件与在线音源插件共用现有 `getMediaSource`。`trackPayload` 会把插件原始条目（`source.raw`）原样回传，媒体服务器插件返回的 `Track` 里携带的服务端 id（如 Plex `ratingKey`、Jellyfin `Id`）就在其中，插件自己按 id 换直链或转码流即可；`quality` 参数照常传入，由插件映射到服务端码率/档位或忽略。宿主只认 `getMediaSource`，`SourceResolver` 不需要按能力分支。
- **不设 `getStreamUrl`**：它与 `getMediaSource` 入参/返回同形（都是 `Track` + `quality` → `{ url, headers?, quality? }`），拆两个方法只会让协议、运行时包装、适配层和 `SourceResolver` 各多一条分支。
- **只补一个可选返回字段 `expiresAt`**：媒体服务器的播放链接与封面地址常带时效（签名 URL / Token）。`MediaSource` 增加可选的 `expiresAt`（Unix 毫秒），`MediaLinkCache` 命中时校验过期时间，过期重取；在线插件不填则行为不变。
- **不设 `getLibraryAlbums` / `getLibraryArtists`**：lekis 的媒体服务器实现只拉曲目，专辑/艺人由宿主按曲目元数据在入库管线里归并（`albums` / `artists` 实体表）；Plex/Jellyfin/Subsonic 也没有便宜的按专辑/艺人分页接口，不为插件增加无谓负担。
- **歌词复用 `getLyric`**：媒体服务器插件按 `TrackSource.raw` 里的服务端 id 取词，不需要新方法。
- 插件声明 `capabilities: ['library', 'playback', 'lyric']`（可选 `search`），`sources` 声明一个 key（如 `plex`、`jellyfin`），`settings` 声明服务器地址 / Token / 用户名等（沿用现有 `Setting` schema，`secret` 掩码存储；`auth` 权限走现有登录托管）。Plex PIN 授权、Jellyfin 账号密码换 token、Subsonic salt+md5 认证都由插件内部处理（`ctx.http`），宿主只托管凭证。
- 同步语义：宿主调 `getLibraryTracks` 分页拉取 → 归一为 `LibraryItem` → 入库管线合并到规范 `tracks`（同一首歌在多个来源各出现一次时按现有匹配规则合并，多来源挂 `track_sources`）；`last_sync_at` 记录同步时间，后续用 `since` 增量。
- 权限：网络请求仍走 `ctx.http`（现有 `network` 权限）；`getMediaSource` / `getLibraryAlbumArtwork` 返回的 `url` 只能是 http/https，宿主在代理里按 `headers` 发起请求并校验。
- 宿主改造：`PluginRecord` 增加 `library` 能力标记与 `apiVersion` 兼容检查（现有 `plugin_definition.dart` 已按 major 一致、minor 不高于宿主校验；`2.1.0` 插件在旧宿主会被提示升级 App）；`PomeloPluginRuntime` 增加 `getLibraryRoots / getLibraryTracks / getLibraryAlbumArtwork / getLibraryPlaylists / getLibraryPlaylist` 包装；`compat/` 增加这些返回值的归一化（`library_adapter.dart`）；`MediaSource` / `source_adapter` 增加 `expiresAt` 解析与缓存过期校验。

> 媒体服务器插件的实现（Plex API、Jellyfin API 等）不在主仓；它们作为独立插件仓交付，与现有酷狗/网易云插件同形态（`packages/pomelo-plugin` 的兄弟项目）。

#### 1.2.3 未来支持计划：写操作与行为上报

以下内容**不进当前版本**，等读取链路稳定后再做；协议先预留，宿主不实现。

**写操作（媒体服务器双向写回）**：

| 方法 | 说明 | 对应 lekis |
|---|---|---|
| `setLibraryLoved` | 收藏/红心写回服务器 | `set_loved` |
| `createLibraryPlaylist` | 在服务器创建歌单 | `create_playlist` |
| `addToLibraryPlaylist` | 往服务器歌单加曲 | `add_to_playlist` |
| `removeFromLibraryPlaylist` | 从服务器歌单移曲 | `remove_from_playlist` |
| `deleteLibraryPlaylist` | 删除服务器歌单 | `delete_playlist` |
| `reportLibraryPlay` | 播放上报到服务器 | `scrobble` |

**行为上报开关（方法粒度，默认关闭）**：

- 现状：`reportPlay` 方法、`report` 能力与宿主调用已存在（`pomelo_plugin_runtime.dart` 的 `reportPlay`，`player_actions.dart` 在位置推进后调用），但**没有用户开关，目前会对声明了 `reportPlay` 的 PM 插件直接上报**；本方案把开关作为未来项补上，接入开关前先确认现有上报行为是否需要默认关闭。
- `report` 能力下的**每个上报方法**单独一个开关，例如 `reportPlay`，未来的 `reportLibraryPlay`；开关列表由插件实际导出的上报方法动态生成，不写死。
- 开关**默认关闭**；宿主调用上报方法前先查开关，关闭时直接跳过、不记错误。
- 开关随 `PluginRecord` 持久化（字段如 `reportSwitches: Map<String, bool>`，缺省为空 = 全部关闭）；插件详情页「上报」分组按方法逐个展示开关。
- 未来新增上报方法时只加方法名，开关自动出现，不改宿主代码。

### 1.3 文件源层（宿主内置）

**接口**（`lib/features/filesource/domain/file_source.dart`，纯 domain，无平台依赖）：

```dart
abstract interface class FileSource {
  String get id;              // file_sources.id
  FileSourceKind get kind;    // local / smb / webdav / nfs / sftp
  String get rootPath;

  /// 列目录（递归或单层）；返回相对路径 + 元数据。
  Stream<FileEntry> list({required String path, bool recursive});

  /// 文件元数据（不存在返回 null）。
  Future<FileEntry?> stat(String path);

  /// 按字节范围读取（播放代理用；range 为空表示整文件）。
  Future<FileRangeStream> openRead(String path, {ByteRange? range});

  /// 连接测试（设置页用）。
  Future<void> testConnection();
}

class FileEntry {
  final String path;       // 相对根目录
  final int size;
  final int mtimeMs;
  final bool isDirectory;
}
```

**内置实现**（`lib/features/filesource/data/`）：

| kind | 实现 | 说明 |
|---|---|---|
| `local` | `LocalFileSource` | `dart:io` 直接读写；Windows/Android 路径 |
| `webdav` | `WebDavFileSource` | HTTP PROPFIND 列目录、GET Range 读取；鉴权走 `credential_ref`（钥匙串） |
| `smb` | `SmbFileSource` | SMB2/3 客户端（原生库或纯 Dart 实现，选型时评估） |
| `nfs` | `NfsFileSource` | NFSv3 客户端 |
| `sftp` | `SftpFileSource` | SSH/SFTP 客户端 |

**文件源层数据模型**：

```sql
file_sources (
  id             INTEGER PRIMARY KEY AUTOINCREMENT,
  uid            TEXT    NOT NULL UNIQUE,
  kind           TEXT    NOT NULL,              -- local / smb / webdav / nfs / sftp
  name           TEXT    NOT NULL,
  root_path      TEXT    NOT NULL,              -- 根目录或共享路径
  config_json    TEXT    NOT NULL DEFAULT '{}', -- 地址/端口/域名等非敏感配置
  credential_ref TEXT    NULL,                  -- 钥匙串引用（不存密码）
  enabled        INTEGER NOT NULL DEFAULT 1,
  priority       INTEGER NOT NULL DEFAULT 0,
  last_scan_at   INTEGER NULL,
  created_at     INTEGER NOT NULL,
  updated_at     INTEGER NOT NULL
)

files (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  source_id    INTEGER NOT NULL REFERENCES file_sources(id) ON DELETE CASCADE,
  path         TEXT    NOT NULL,                -- 相对 root_path
  size         INTEGER NOT NULL,
  mtime_ms     INTEGER NOT NULL,
  tag_hash     TEXT    NULL,                    -- 标签内容哈希，决定是否重读标签
  scan_state   TEXT    NOT NULL DEFAULT 'pending', -- pending / tagged / error
  scan_error   TEXT    NULL,
  audio_json   TEXT    NULL,                    -- AudioProps：codec/sampleRate/bitDepth/channels/bitrateKbps
  fingerprint  TEXT    NULL,
  last_seen_at INTEGER NOT NULL,
  UNIQUE (source_id, path)
)
```

**扫描流程**：

1. 用户添加文件源（设置页选 kind、填地址/根路径/凭据）→ 写 `file_sources`，凭据存钥匙串（`credential_ref`）。
2. 扫描器按 `FileSource.list(recursive: true)` 遍历 → 对每个音频文件对比 `files`（按 `source_id + path`，`size/mtime_ms` 未变且 `tag_hash` 未变则跳过）→ 读标签（现有 `audiotags`/自研解析，或后续接媒体解析库）与音频属性（时长/采样率/位深/码率/编码）→ 写 `files`。
3. `.cue` 文件解析为多个区间（`start_ms/end_ms/cue_path`），共享同一 `file_id`。
4. 扫描结果产出 `LibraryItem`（`origin_kind = 'file'`，带 `file_id` 与 `origin_key = 'file:<path>'`）→ 走统一入库管线。
5. 播放时 `FileSource.openRead(path, range)` 返回字节流，由现有 `MediaProxyServer` 以 HTTP Range 转发给 mpv；**不经过插件运行时**。现有本地来源 `pluginId == 'local'` 的直读路径（`SourceResolver.resolve` 里 `File(local.id).exists()`）在 v7 中并入 `origin_kind = 'file'`，不再用 `kLocalPluginId` 伪装成插件来源。

**与插件的关系**：文件源层是宿主内置 feature，不涉及 JS 插件协议；它只依赖 `file_sources`/`files` 与 `FileSource` 接口。文件源产出的来源与插件来源在 `track_sources` 中并列，播放选源、兜底、匹配合并规则完全一致。

---

## 2. 规范媒体库数据模型（schema v7）

### 2.1 来源挂载（统一两类来源）

```sql
track_sources (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id    INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  origin_kind TEXT    NOT NULL,                  -- plugin / file
  plugin_id   TEXT    NULL REFERENCES plugins(id) ON DELETE CASCADE,   -- origin_kind=plugin
  file_source_id INTEGER NULL REFERENCES file_sources(id) ON DELETE CASCADE, -- origin_kind=file
  file_id     INTEGER NULL REFERENCES files(id) ON DELETE CASCADE,     -- origin_kind=file
  external_id TEXT    NULL,                      -- origin_kind=plugin：插件条目 id（服务器 id / 在线 id）
  source_key  TEXT    NULL,                      -- origin_kind=plugin：音源 key（多源插件）
  origin_key  TEXT    NOT NULL,                  -- 稳定标识：plugin → 现有 identity；file → 'file:<path>'
  start_ms    INTEGER NOT NULL DEFAULT 0,        -- CUE 分轨
  end_ms      INTEGER NULL,
  cue_path    TEXT    NULL,
  quality_score INTEGER NOT NULL DEFAULT 0,      -- 选源评分（无损/码率/采样率/位深推导）
  priority    INTEGER NOT NULL DEFAULT 0,
  payload_json TEXT   NOT NULL DEFAULT '{}',     -- 插件原始条目（仅 compat 读写）；file 来源为空
  added_at    INTEGER NOT NULL,
  last_seen_at INTEGER NULL
)
```

部分唯一索引：

```sql
-- 插件来源：同一插件 + 音源 key + 条目 id 唯一（沿用旧 identity 语义）
CREATE UNIQUE INDEX idx_source_plugin_unique ON track_sources(plugin_id, source_key, external_id)
  WHERE origin_kind = 'plugin';
-- 文件来源：同一文件可因 CUE 拆多条；非 CUE 时 (file_id, start_ms=0) 唯一
CREATE UNIQUE INDEX idx_source_file_unique ON track_sources(file_source_id, file_id, start_ms)
  WHERE origin_kind = 'file';
```

### 2.2 曲目与实体

```sql
tracks (
  id             INTEGER PRIMARY KEY AUTOINCREMENT,
  uid            TEXT    NOT NULL UNIQUE,        -- UUIDv4，跨设备稳定
  title          TEXT    NOT NULL,
  sort_title     TEXT    NULL,
  title_sort_key TEXT    NOT NULL DEFAULT '',    -- 拼音/首字母排序键
  album_id       INTEGER NULL REFERENCES albums(id) ON DELETE SET NULL,
  track_no       INTEGER NULL,
  disc_no        INTEGER NULL,
  year           INTEGER NULL,
  duration_ms    INTEGER NOT NULL DEFAULT 0,
  composer       TEXT    NULL,
  lyricist       TEXT    NULL,
  artwork_id     INTEGER NULL REFERENCES artworks(id) ON DELETE SET NULL,
  created_at     INTEGER NOT NULL,
  updated_at     INTEGER NOT NULL
)

artists (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  uid        TEXT    NOT NULL UNIQUE,
  name       TEXT    NOT NULL,
  sort_name  TEXT    NULL,
  name_norm  TEXT    NOT NULL UNIQUE,
  artwork_id INTEGER NULL REFERENCES artworks(id) ON DELETE SET NULL,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)

albums (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  uid         TEXT    NOT NULL UNIQUE,
  title       TEXT    NOT NULL,
  title_norm  TEXT    NOT NULL,
  artist_norm TEXT    NOT NULL DEFAULT '',
  year        INTEGER NULL,
  artwork_id  INTEGER NULL REFERENCES artworks(id) ON DELETE SET NULL,
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  UNIQUE (title_norm, artist_norm)
)

track_artists (
  track_id  INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  artist_id INTEGER NOT NULL REFERENCES artists(id) ON DELETE CASCADE,
  role      TEXT    NOT NULL DEFAULT 'main',     -- main / album_artist / composer / lyricist
  position  INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (track_id, artist_id, role)
)

genres ( id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE )
track_genres (
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  genre_id INTEGER NOT NULL REFERENCES genres(id) ON DELETE CASCADE,
  PRIMARY KEY (track_id, genre_id)
)

artworks (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  hash       TEXT    NOT NULL UNIQUE,            -- 原图内容 sha256；URL 未知时用 sha256(url) 占位
  source     TEXT    NOT NULL,                   -- remote / embedded / file / server
  url        TEXT    NOT NULL DEFAULT '',
  width      INTEGER NULL,
  height     INTEGER NULL,
  palette    TEXT    NULL,
  cache_path TEXT    NOT NULL DEFAULT '',        -- 磁盘缓存相对路径（图片本体不进库）
  created_at INTEGER NOT NULL
)
```

### 2.3 音质档位、搜索键

```sql
track_variants (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  source_id   INTEGER NOT NULL REFERENCES track_sources(id) ON DELETE CASCADE,
  quality_key TEXT    NOT NULL,
  bitrate     INTEGER NULL,
  sample_rate INTEGER NULL,
  bit_depth   INTEGER NULL,
  format      TEXT    NULL,
  available   INTEGER NOT NULL DEFAULT 1,
  UNIQUE (source_id, quality_key)
)

track_search_keys (
  track_id         INTEGER PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  title_key        TEXT    NOT NULL,
  artist_key       TEXT    NOT NULL,
  title_first_char TEXT    NOT NULL,
  duration_ms      INTEGER NULL,
  version_tag      TEXT    NOT NULL DEFAULT ''
)
```

### 2.4 歌词与用户数据

```sql
lyrics (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id     INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  format       TEXT    NOT NULL,
  content      TEXT    NOT NULL,
  content_hash TEXT    NOT NULL,
  source       TEXT    NOT NULL,                 -- plugin:<id> / embedded / file / manual
  offset_ms    INTEGER NOT NULL DEFAULT 0,
  confidence   REAL    NOT NULL DEFAULT 1.0,
  is_active    INTEGER NOT NULL DEFAULT 1,
  created_at   INTEGER NOT NULL,
  UNIQUE (track_id, format, source, content_hash)
)

track_user_state (
  track_id          INTEGER PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  loved             INTEGER NOT NULL DEFAULT 0,
  favorite_position INTEGER NULL,
  rating            INTEGER NULL,
  play_count        INTEGER NOT NULL DEFAULT 0,
  last_played_at    INTEGER NULL,
  created_at        INTEGER NOT NULL,
  updated_at        INTEGER NOT NULL
)

play_history (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id    INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  device_id   TEXT    NULL,
  played_at   INTEGER NOT NULL,
  listened_ms INTEGER NOT NULL DEFAULT 0,
  valid_play  INTEGER NOT NULL DEFAULT 0,
  completed   INTEGER NOT NULL DEFAULT 0,
  scrobbled   INTEGER NOT NULL DEFAULT 0
)

playlists (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  uid        TEXT    NOT NULL UNIQUE,
  name       TEXT    NOT NULL,
  kind       TEXT    NOT NULL DEFAULT 'static',
  rules_json TEXT    NULL,
  deleted    INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)
playlist_items (
  playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  position    INTEGER NOT NULL,
  track_id    INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  added_at    INTEGER NOT NULL,
  PRIMARY KEY (playlist_id, position)
)

playback_queue_items (
  position   INTEGER PRIMARY KEY,
  track_id   INTEGER NULL REFERENCES tracks(id) ON DELETE SET NULL, -- 已入库曲目
  track_json TEXT    NULL,                                          -- 未入库曲目（仅在尚未入库时非空）
  CHECK ((track_id IS NOT NULL) OR (track_json IS NOT NULL))
)
playback_cursors (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  queue_index INTEGER NOT NULL, position_ms INTEGER NOT NULL,
  duration_ms INTEGER NULL, mode TEXT NOT NULL
)
meta ( key TEXT PRIMARY KEY, value TEXT NOT NULL )
```

**队列中未入库曲目**：现有 `QueueLibraryLinker` 允许队列保留 `Track.id == null` 的曲目（入队时未命中媒体库、播放时才入库），只存 `track_id` 会丢这类曲目，因此用上面的 `playback_queue_items` 双列：已入库曲目只存 `track_id`（不再复制整条 JSON）；未入库曲目暂存 `track_json`，播放时入库后回填 `track_id` 并清空 `track_json`。

---

## 3. 统一流程

### 3.1 来源接入

```
【上游】两类来源（插件 / 宿主内置文件源）
  ① 插件（同一协议、同一运行时）
       - 在线音源插件：search / getMusicInfo / 榜单 / 收藏
       - 媒体服务器插件（Plex / Navidrome / Jellyfin / Emby）：额外声明 library 能力，当前只读 getLibraryRoots / getLibraryTracks / getLibraryAlbumArtwork / getLibraryPlaylists / getLibraryPlaylist
  ② 文件源（宿主内置，local / SMB / WebDAV / NFS / SFTP）：FileSource.list / readTags
                │
                ▼
【宿主侧】来源适配层（把上游原始条目归一成 LibraryItem，不产生播放链接）
  ① 插件 → compat 归一
       - 在线音源：搜索结果 / 详情 / 收藏导入触发（现有路径）
       - 媒体服务器：library_adapter 调 getLibraryTracks / getLibraryPlaylists 分页拉取后归一
  ② 文件源 → FileSourceScanner 扫描 + 读标签 + CUE 拆区间
                │
                ▼
        LibraryItem（统一字段，originKind = plugin | file）
                │
                ▼
  入库管线：实体解析 → 匹配 → 事务落库
                │
                ▼
  规范媒体库（tracks / artists / albums / genres / artworks / lyrics / track_sources）

【播放取链】不经过来源适配层：
  SourceResolver → 读 track_sources → 按 origin_kind 分流
    file   → FileSource.openRead
    plugin → 插件 getMediaSource（在线音源与媒体服务器插件同一个方法）
```

> 说明：图里的「来源适配层」是**宿主侧代码**，不是上游。插件只有一类上游（同一协议、同一运行时），只是按声明能力走不同的归一入口：在线音源走现有 `compat`，媒体服务器多一个 `library_adapter` 负责 `getLibrary*` 的归一；文件源走扫描器。两者都只产出 `LibraryItem`，不参与播放取链。

`LibraryItem`（统一入参，两个适配层都产出它）：

```
LibraryItem {
  originKind: plugin | file
  pluginId?, sourceKey?, externalId?, payloadJson?     // plugin 来源
  fileSourceId?, fileId?, filePath?, startMs, endMs, cuePath? // file 来源
  title, artists[], album?, albumArtist?, genres[], year?, trackNo?, discNo?,
  durationMs, composer?, lyricist?,
  audio: AudioProps?, qualityScore,
  artworkCandidates: [ArtworkCandidate],
  lyricCandidates: [LyricCandidate],
  versionTag
}
```

### 3.2 入库管线（与来源无关）

1. **实体解析**：`artists(name_norm)` / `albums(title_norm, artist_norm)` / `genres(name)` / `artworks(hash)` upsert；维护 `track_artists` / `track_genres` / `tracks.album_id` / `artwork_id`。
2. **匹配合并**：沿用现有 `track_matcher`（精确 identity → 版本否决 → 规则 → 打分），合并到已有 `track`，多来源追加 `track_sources`；新曲目生成 `uid`。
3. **落库事务**：写 `tracks` / `track_sources` / `track_variants` / 实体关联 / `track_search_keys`；幂等，重复入库只更新来源与空字段。
4. **来源写入规则**：
   - `plugin` 来源：`origin_key = sourceKey:id`（无 sourceKey 时 `pluginId:id`，与现有 identity 一致），`payload_json` 保存插件原始条目（只有插件 compat 层读写）；
   - `file` 来源：`origin_key = 'file:<path>'`，`file_id` 指向 `files`，CUE 区间写 `start_ms/end_ms/cue_path`。
   - **插件卸载**：现有删除插件会删除 `plugins` 行；`track_sources.plugin_id` 的 `ON DELETE CASCADE` 会连带删掉该插件的全部来源。若曲目只剩该来源，`tracks` 行会失去可播放来源。方案改为 `ON DELETE SET NULL`（`plugin_id` 可空），卸载后来源行保留但标记不可用（`plugin_id IS NULL`），播放时跳过；曲目实体不丢，重新安装同 id 插件后可按 `origin_key` 重连。

### 3.3 浏览与搜索

- 库内浏览/搜索全部基于规范实体（`loadAlbums` / `loadArtists` / `loadTracksByAlbum` / `loadTracksByArtist` / 归一化搜索键），不感知来源。
- 在线搜索：搜索页调启用插件的 `search`；媒体服务器插件也可通过 `search` 或 `getLibraryTracks` 返回结果；文件源不提供在线搜索（只在库内搜索）。
- 媒体服务器库同步（只读）：用户点「同步」→ `getLibraryRoots` 选根（或连通性检查）→ `getLibraryTracks` 分页拉取 → 入库；`getLibraryPlaylists` 拉取服务器歌单摘要，`getLibraryPlaylist` 拉取曲目并在本地建立只读歌单（写回服务器列入未来计划）。
- 文件源扫描：设置页「扫描」触发，按 `FileSource` 增量扫描；扫描结果入库后与插件曲目自动合并。

### 3.4 播放解析

保持 ARCHITECTURE §6.5 固定形态（代理地址 → mpv → 结束，取链在代理 HTTP 请求里完成）：

```
SourceResolver.resolve(trackId)
  → 读 track_sources（按 priority / quality_score 排序）
  → origin_kind = 'file'：FileSource.openRead(path, range) → 流式转发（Range）
  → origin_kind = 'plugin'：getMediaSource（在线音源与媒体服务器插件共用；
                            媒体服务器插件按 Track 里的服务端 id 换直链/转码流）
  → 失败换下一个来源（跨插件 / 跨文件源 / 跨类型兜底）
  → 成功缓存链接（带 expiresAt，过期重取）并回写
```

- `getMediaSource` 返回 `{url, headers?, quality?, expiresAt?}` 统一由 `source_adapter` 归一为 `MediaSource`；代理带上 headers 取流。
- 选源排序：`priority`（来源自身优先级）优先于 `quality_score`（无损/码率/采样率/位深推导），同为 0 时按 `track_sources` 写入顺序；与现有 `SourceResolver` 按 `trackSources` 顺序尝试一致，`quality_score` 只在用户未指定优先级时参与排序。
- 队列与游标只存 `track_id`（未入库曲目暂存 `track_json`，见 §2.4）；不在播放流程 `await` 取链，不在 `open()` 后等待/轮询。

### 3.5 封面与歌词

- **封面**：`artworks` 存元数据（hash/url/cache_path/尺寸/调色板），图片仍在 `MediaProxyServer` 的 `<cacheRoot>/cover/` 缓存；文件源可读内嵌封面写 `artworks(source='file')`；插件/服务器返回封面 URL 写 `artworks(source='remote')`；媒体服务器的专辑封面通过 `getLibraryAlbumArtwork` 取地址（带 `headers` / `expiresAt`），由宿主代理下载；同内容 hash 合并。
- **歌词**：先读 `lyrics` 生效版本；未命中向支持 `lyric` 的插件取（`getLyric`，媒体服务器插件按 `TrackSource.raw` 里的服务端 id 取），文件源可读内嵌歌词；写入 `lyrics` 并设 `is_active`；切换版本只改标记。

### 3.6 用户数据与备份

- 收藏/评分/播放次数/最近播放统一 `track_user_state`；播放会话写 `play_history`；歌单 `playlists` / `playlist_items`。当前版本收藏与歌单只在本地写，不调用插件写回方法；媒体服务器收藏写回（`setLibraryLoved`）与歌单写回列入未来计划（§1.2.3）。
- 行为上报当前版本不新增开关：`reportPlay` 已存在且在播放位置推进后调用（见 §1.2.3 现状说明），没有用户开关；本方案不扩展上报方法，等以后补方法粒度开关（默认关闭）再统一治理。
- 备份 format 5：导出 `plugins`、`file_sources`（非敏感配置）、`tracks`、实体表、`artworks`、`track_sources`、`track_variants`、`lyrics`、`track_user_state`、`play_history`、`playlists`、`playlist_items`、`playback_queue_items`、`playback_cursors`、`meta`。
- `files` 不进备份（可重建扫描缓存）；恢复后文件源重扫并按 `path` 重连 `track_sources.file_id`。

---

## 4. 代码落点与分层

| 层 | 位置 | 内容 |
|---|---|---|
| domain | `lib/features/library/domain/` | 实体模型、`LibraryItem`、`normalize.dart`、`matcher.dart`（`track_matcher` 从 `plugins/compat/` 迁入：它只依赖归一化文本，不读插件原始数据，可归 library）、`source_ranker.dart` |
| data | `lib/features/library/data/` | v7 schema（`database.dart`/`tables.dart`）、`track_library_repository.dart`（ingest/实体查询/来源查询）、`lyric_repository.dart`、`playlist_repository.dart`、`user_state_repository.dart` |
| 文件源（新 feature） | `lib/features/filesource/` | `domain/file_source.dart`（接口 + `FileEntry`/`ByteRange`）、`data/local_file_source.dart`、`data/webdav_file_source.dart`、`data/smb_file_source.dart`、`data/nfs_file_source.dart`、`data/sftp_file_source.dart`、`data/file_source_repository.dart`、`data/file_scanner.dart`（扫描 + 标签 + `audio_json`） |
| 插件协议扩展 | `packages/pomelo-plugin/docs/plugin-format.md`（规范）+ `lib/features/plugins/runtime/pomelo_plugin_runtime.dart` + `lib/features/plugins/compat/library_adapter.dart` + `lib/features/plugins/domain/plugin_definition.dart`（`library` 能力） | 新增 `getLibraryRoots/getLibraryTracks/getLibraryAlbumArtwork/getLibraryPlaylists/getLibraryPlaylist`（只读）；`MediaSource` 补可选 `expiresAt`；`PluginRecord` 记 `library` 能力；写操作与上报开关见 §1.2.3（未来） |
| 播放 | `lib/features/playback/application/source_resolver.dart` | 按 `track_sources.origin_kind` 分流到文件源或插件；`plugin` 来源统一走 `getMediaSource`；`MediaLinkCache` 校验 `expiresAt` |
| 代理 | `lib/features/playback/data/media_proxy_server.dart` | 保持现有代理；文件源 Range 流与插件链接统一入口；封面缓存回填 `artworks` |
| 备份 | `lib/features/backup/data/library_backup_sections.dart` | 新表导出/恢复，format 5 |
| 架构守卫 | `test/architecture/layer_rules_test.dart` | 新增约束：`payload_json` 只允许插件 compat 层读写；`filesource/` 不依赖 `plugins/`、`presentation/`；`domain/` 不依赖 `data/` |

---

## 5. 迁移（schema v6 → v7）

一次性迁移，不保留旧结构：

1. **建新表**：§2 全部表与索引（`IF NOT EXISTS`）。
2. **旧插件来源 → 新 `track_sources`**：
   - 旧 `track_sources` 行 → `origin_kind='plugin'`、`plugin_id` 保留、`source_key` 保留、`external_id = 旧 source_id`、`origin_key = 旧 identity`、`payload_json = 旧 raw`、`priority` 保留；`quality_score` 由旧 `track_variants` 推导；
   - 旧 `track_variants` → 新 `track_variants(source_id=新来源 id, ...)`；
   - 旧 `tracks` → 新 `tracks`：生成 `uid`、`releaseDate` 解析 `year`、`durationMs → duration_ms`、`title_sort_key` 生成；
   - 旧 `artists` JSON → `artists` + `track_artists`；旧 `album` → `albums` + `album_id`；旧 `genre` → `genres` + `track_genres`；旧 `artwork` URL → `artworks(sha256(url) 占位)` + `artwork_id`；
   - `track_search_keys` 重算写入新表。
3. **旧用户数据**：`favorites` → `track_user_state(loved=1, favorite_position)`；`play_history` 保留并回填 `play_count/last_played_at`；`playback_queue.track_json` 解析出 `id` → 新 `playback_queue_items(track_id)`；无 `id` 的保留 `track_json`（见 §2.4）；`playback_cursors` 迁移。
4. **DROP 旧表**：旧 `tracks`/`track_sources`/`track_variants`/`favorites`/`play_history`/`playback_queue`/`snapshots` 在事务末尾删除；`plugins` 保留。
5. **迁移测试**：v6 种子数据 → v7 断言来源映射、实体拆分、uid 唯一、队列迁移、聚合回填；重复执行幂等。

> 备份 format 4 → 5，旧包拒绝恢复（延续现有不兼容策略）。文件源是新增 feature，v7 之前无 `file_sources`/`files` 数据。

---

## 6. 实施顺序与验收

| 阶段 | 内容 | 验收 |
|---|---|---|
| **P0 模型与迁移** | §2 全部表 + v6→v7 迁移 + 迁移测试 + `TrackLibraryRepository` 改为新模型（ingest/实体查询/来源查询） | `flutter analyze`；`flutter test`；迁移测试；现有仓库/备份/播放相关测试按新模型更新并通过 |
| **P1 插件协议扩展 + 入库管线** | PM 规范补 `library` 能力（只读方法与 `expiresAt`）；`PomeloPluginRuntime` 新增方法；`library_adapter` 归一化；`LibraryItem` + 入库管线（实体解析 + 匹配合并）；现有在线插件适配到 `LibraryItem` | 协议规范文档更新；插件运行时/适配器单测；插件搜索/详情 → 入库 → 实体查询测试；`track_matcher` 测试迁移后仍通过 |
| **P2 文件源层（先 local）** | `FileSource` 接口 + `LocalFileSource` + `file_sources`/`files` repository + 扫描器（标签/`audio_json`/CUE）+ 入库；设置页添加本地目录入口 | 本地目录扫描 → 入库 → 播放 Range 读取单测；增量扫描/重扫幂等 |
| **P3 播放解析切换** | `SourceResolver` 按 `origin_kind` 分流（file 走 `FileSource.openRead`，plugin 统一走 `getMediaSource`）；`MediaLinkCache` 校验 `expiresAt`；队列改 `track_id` | 选源排序/兜底/跨类型单测；保持 §6.5 形态 |
| **P4 网络文件源** | `WebDavFileSource` / `SmbFileSource` / `NfsFileSource` / `SftpFileSource`（逐个接入） | 每个实现连接/列目录/stat/Range 单测（可用本地 mock 服务） |
| **P5 封面/歌词/用户数据** | `artworks` 回填与缓存；`lyrics` 落库与取词；`track_user_state`/`play_history`/歌单 repository；备份 v5 | 对应 repository 单测；备份 round-trip |

每阶段验收命令：

```bash
source ./env.sh
flutter analyze
flutter test
dart format lib test
```

---

## 7. 明确不做 / 延后

| 项 | 结论 | 原因 |
|---|---|---|
| 宿主内置 Plex/Navidrome/Jellyfin/Emby 客户端 | **不做** | 它们按插件协议实现，宿主零平台知识 |
| Rust 核心、独占输出、DSD/APE/无缝播放 | **不做（以后再说）** | 与 media_kit 路线冲突；lekis 不用 mpv 的原因与单点评估方向见 [lekis-gap-analysis.md](lekis-gap-analysis.md) §2.2.1 |
| 改用 Rust/rquickjs 或增加 WASM/Rule 插件运行时 | **不做（以后再说）** | 现有 Dart FFI + 独立 Isolate（QuickJS-NG 0.14.0）已支撑 PM/MusicFree/LX 兼容；对比见 [lekis-gap-analysis.md](lekis-gap-analysis.md) §2.2.2 |
| HLC 多设备同步、CRDT 歌单位置 | **延后** | 已预留 `uid`/`deleted` |
| 智能歌单规则求值 | **延后** | 表结构预留 `kind`/`rules_json` |
| 库健康/重复检测、人工合并拆分 | **延后** | 可基于新实体表实现 |
| 离线下载状态机 | **延后** | 现有媒体缓存已覆盖流式播放 |
| 播客/电台 | **不做** | 与当前定位无关 |
| 拼音 FTS5 全文搜索 | **延后** | 先用 `title_sort_key` + 归一化键 |
| 媒体服务器插件本身（Plex 等） | **主仓外** | 独立插件仓交付，按 PM 规范实现 |
| 媒体服务器写操作（收藏写回、歌单增删改） | **未来支持** | 协议预留方法，见 §1.2.3；先做只读同步 |
| 行为上报（`reportPlay` / `reportLibraryPlay`） | **未来支持** | `reportPlay` 已有宿主调用但无开关（见 §1.2.3）；方法粒度开关、默认关闭，本方案不扩展上报方法 |

---

## 8. 风险与取舍

1. **插件协议升版**：新增 `library` 能力与 `getLibrary*` 方法属于 minor 版本增量（`apiVersion` 从 `2.0.0` 升到 `2.1.0`，宿主 `kPmApiVersion` 同步升到 `2.1.0`，向后兼容：老插件 `2.0.0` 仍被接受）；`MediaSource.expiresAt` 为可选字段，老插件不填不受影响；宿主对未声明 `library` 的插件行为不变。需同步更新 `plugin-format.md` 与 `plugin_definition.dart` 的能力表/校验。
2. **文件源协议实现量**：`smb`/`nfs`/`sftp` 需要网络协议客户端（可能引入原生库）；先用 `local` 跑通整条链路，再逐个接入，接口不变。
3. **迁移风险**：v7 迁移要处理旧 `track_json`、JSON 字段、外键顺序；分批 + 事务 + 可重入，大库实测启动耗时。
4. **封面 hash 占位**：迁移初期 `artworks.hash = sha256(url)`，实际下载后按内容 hash 合并；短期允许重复行。
5. **`files` 不进备份**：恢复后需重扫文件源；`track_sources.file_id` 置空并标记待重连。
6. **播放形态不得被改造破坏**：`SourceResolver` 只在代理请求路径调用；不得在点播放时 `await` 选源（沿用 ARCHITECTURE §6.5 与 pitfalls §16）。
7. **文件源与插件来源合并**：同一首歌同时来自本地文件和在线插件时按 `track_matcher` 合并到同一 `track`，多来源挂 `track_sources`；误合并的人工拆分能力后续再加。
