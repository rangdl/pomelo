# WebDAV 备份功能 · 设计方案

> 状态：已实现（2026-12-15 更新为当前格式与全量恢复语义）
> 目标：把用户数据备份到任意 WebDAV 服务器（坚果云、Nextcloud、群晖、Alist 等），并支持从远端恢复。

## 0. 已确认决策（评审结论）

1. **备份包 = 单个 zip**（2026-12-15 更新：包内按功能分文件，外加 `manifest.json`；早期单 JSON 方案已废弃）。
2. **仅做手动备份 / 手动恢复**（不做启动/定时自动备份）。
3. **WebDAV 密码不接受明文存储**：改用 `flutter_secure_storage`（本功能唯一新增依赖），`settings.json` 只存其余非敏感配置。
4. **备份范围可选**：设置页提供勾选项（设置 / 媒体库 / 收藏 / 播放记录 / 插件 / 播放队列 / 自定义字体），用户自选打包哪些。收藏、播放记录、播放队列勾选时强制联动媒体库。
5. **远端只保留最新一份**：固定文件名 `pomelo-backup-latest.zip`，先 PUT 到 `.tmp` 再 MOVE 覆盖，不做多份留存；备份成功后尽力清理旧版 `.json`。服务器不支持 MOVE 时回退为直接 PUT 覆盖。
6. **不引入 WebDAV 第三方依赖**：自研薄封装，原因见 §3.1。

## 0.1 当前实现（2026-12-15）

- **格式版本**：`BackupManifest.currentFormat = 4`；zip 包的清单必须是 format 4，其他版本（含 format 2/3）在解码时直接拒绝。非 zip 的旧版单 JSON 包（format 1）仍由 `BackupArchive.decodeLegacyJson` 兼容识别，`BackupService` 恢复时按 `zip 正式名 → zip .tmp → 旧 JSON 正式名 → 旧 JSON .tmp` 依次兜底；备份成功后尽力删除远端旧 JSON。
- **范围**：`BackupSection` = settings / library / favorites / history / plugins / playback / font。
  - 收藏、播放记录、播放队列的 `track_id` 引用媒体库数字 id，配置层 `requiresLibrary` 保证勾选时自动带上 `library`。
  - 听歌统计不再单独备份，数据源是播放记录（`history`）。
- **导出**：媒体库导出 `tracks` / `track_sources` / `track_variants`（保留数字 id）；收藏导出 `favorites`；播放记录导出 `play_history`；插件导出记录与 KV 存储（默认剔除认证凭证，可用 `includeCredentials` 开启）；播放队列导出快照；字体以原始二进制存放。
- **恢复**：**全量语义**——勾选且包内有的范围清空本地对应表后按备份数字 id 原样写回；未勾选的范围清空本地数据（`settings` 除外，保留本地 `webdav` 配置；`plugins` 只清 `plugins` 表，不清 `plugins/storage` 目录；`font` 清空 `fonts/`）；不做增量合并、不按 identity 匹配。
- **回滚**：恢复前把将被覆盖的本地数据导出到 `backup_restore_tmp/`（库内 section 汇总为 `library.json`，字体与插件 KV 目录各自复制一份），写失败时从快照还原，且只回滚失败项。

## 1. 现状盘点：要备份哪些数据

所有持久化数据都落在 `getApplicationSupportDirectory()`（下称 `appSupport`）下。2026-12-15 起，用户数据主体已在 `library.sqlite`，备份按 section 从库导出：

| 数据 / 文件 | 内容 | 体积 | 是否备份 | 说明 |
|---|---|---|---|---|
| `settings.json` | 全部设置（主题、音质、缓存上限、字体选择、TLS、熔断、兜底链…） | 小 | ✅ 核心 | 一个 JSON，含所有设置字段 |
| `library.sqlite` 媒体库 | 曲目、播放来源、音质档位 | 中 | ✅ 核心 | `library` section；收藏/播放记录/队列依赖它 |
| `library.sqlite` 收藏 | `favorites` 表 | 小 | ✅ 核心 | 与播放记录分表 |
| `library.sqlite` 播放记录 | `play_history` 表（一次播放一行） | 小 | ✅ 核心 | 历史列表与听歌统计的共同数据源 |
| `library.sqlite` 插件 | `plugins` 表（元信息 + 源码 source 字段） | 中 | ✅ 核心 | 源码内嵌在记录里，恢复即还原插件 |
| `plugins/storage/*.json` | 插件持久化 KV（按插件 id base64url 命名） | 小 | ✅ 随 `plugins` | 一个插件一个 JSON 文件；随插件范围一起打包/覆盖 |
| `library.sqlite` 播放队列 | `playback_queue` / `playback_cursors`（导出为快照 JSON） | 小 | ✅ 可选 | 换了设备意义不大，但无副作用 |
| `fonts/custom.ttf` | 用户自定义字体 | 大（可能数 MB） | ⚠️ 可选 | 默认不备，避免包体膨胀；可做开关 |
| `window_state.json` | 窗口位置/大小 | 极小 | ❌ 不备 | 桌面端专属，跨设备无意义 |
| `media_links.json` | 播放直链缓存 | 中 | ❌ 不备 | 直链可能失效，恢复后无意义 |
| `logs/` | 运行日志 | 大 | ❌ 不备 | 排障用，不该进备份 |
| 音频/封面缓存 | 边播边存媒体 | 极大 | ❌ 不备 | 可再生，属“缓存”不属“数据” |

**结论**：核心备份集 = 设置 + 媒体库 + 收藏 + 播放记录 + 插件（+ 可选播放队列 / 字体）。这套正好是「用户配置与个人数据」，不含任何可再生缓存。

## 2. 备份包格式

单个压缩包一次上传，而非多文件逐个传——先 PUT 到临时名再 MOVE 覆盖正式名，避免多文件半成功，也避免覆盖时中途断网截断唯一备份（服务器不支持 MOVE 时退化为直接 PUT）。

- 格式：`zip`。
- 命名：固定文件名 `pomelo-backup-latest.zip`（远端只保留最新一份，每次先 PUT `.tmp` 再 MOVE 覆盖）。
- 包内结构：`manifest.json` + 每个 section 一个文件（`settings.json`、`library.json`、`favorites.json`、`history.json`、`plugins.json`、`playback.json`、`fonts/<name>`、`plugin-storage/<name>`）。
  ```jsonc
  {
    "format": 4,               // 备份格式版本；zip 包不是 4 则拒绝恢复
    "kind": "pomelo-backup-zip",
    "createdAt": "2026-...Z",
    "appVersion": "0.1.18+19",
    "os": "android / ios / windows",
    "entries": [
      { "path": "settings.json", "section": "settings", "size": 123, "sha256": "..." }
    ]
  }
  ```
  复用 `JsonFileStore` 的 `{schemaVersion, data}` 思路：至少带 `format` 版本号，恢复时校验，不兼容就拒绝而不是写坏数据。所有项随范围勾选可选出现。

## 3. WebDAV 协议交互

WebDAV 是 HTTP 扩展，`dart:io HttpClient` 即可实现，**无需新增依赖**。所需最小方法集：

### 3.1 为什么自研而不引入 WebDAV 包（实测结论）

pub.dev 上可用的包全部依赖 `dio`，而本项目完全没用 dio（网络栈都是原生 `HttpClient`）：

| 包 | 维护状态 | 依赖 | 问题 |
|---|---|---|---|
| `webdav_client` 1.2.2 | 2024-05 停更 | dio, xml, convert | 停更；内部自建 dio，`newClient` 不暴露证书回调 → 无法支持自签证书 |
| `webdav_client_plus` 3.0.0 | 活跃 | dio, xml, crypto, convert | 低人气 fork，同样强制 dio |
| `webdav` | 2020，SDK<3 | retry, xml | 无法用于当前 SDK |

叠加本项目已有 `tlsPolicy.allowInvalidCertificate` 需求（自建 WebDAV 常用自签证书），第三方包反而不好用。需求仅 PROPFIND / MKCOL / PUT / GET / MOVE / DELETE 六个 HTTP 动作，自研比引包更可控、零依赖。

| 操作 | HTTP | 用途 |
|---|---|---|
| 探测目录 | `PROPFIND` (Depth: 0/1) | 校验地址/凭据、判断文件是否存在 |
| 建目录 | `MKCOL` | 目标子目录不存在时创建（baseUrl 路径逐段 + `pomelo/`；已存在 405 容忍） |
| 上传 | `PUT` | 上传到临时名 `pomelo-backup-latest.zip.tmp`（服务器不支持 MOVE 时直接 PUT 正式名） |
| 下载 | `GET` | 读回备份用于恢复（正式名 / `.tmp` / 旧 JSON 兜底） |
| 移动 | `MOVE` | 将 `.tmp` 覆盖到正式名；遇到 409（坚果云无视 `Overwrite: T`）先 `DELETE` 目标再重试一次 |
| 删除 | `DELETE` | 移动前的目标清理与备份成功后清理旧版 `.json`（尽力而为） |

要点：
- **认证**：Basic Auth（绝大多数 WebDAV 支持）。只做 Basic，够用。
- **超时**：连接 15s、读写 60s（备份可能几 MB），参考 `plugin_repository._download` 的写法。
- **TLS**：复用现有 `tlsPolicy.allowInvalidCertificate` 语义——自建 WebDAV 常用自签证书，需允许用户放宽校验（`HttpClient.badCertificateCallback`）。
- **路径拼接**：`baseUrl + "/pomelo/" + filename`，注意去除多余斜杠、对文件名 URL 编码（中文目录/空格）。
- **错误映射**：401 → 账号密码错；403 → 无权限；404 路径不存在；405 操作不允许；409 → 远端冲突（目录缺失或目标文件被占用）；429 → 请求过频；503 → 暂不可用；507 → 空间不足；`< 200 || >= 300` 统一抛可读错误。

### 3.2 坚果云等访问限制加固（已实现）

坚果云对 WebDAV 有硬性限制：**每 30 分钟最多 600 次请求**，免费版每月上传流量有限，超限返回 429 甚至临时封禁。`WebDavClient` 内置三道防线：

1. **全局限流**（所有实例共享）：滚动 30 分钟窗口计数，上限 **580 次**（留 20 次余量），并对相邻请求保持 **≥350ms** 最小间隔；窗口内超限直接抛可读的 429 异常、不再打服务器。
2. **退避重试**：429 / 500 / 502 / 503 / 504 与网络异常、超时，按指数退避（带 ±20% 抖动，上限 30s，尊重 `Retry-After`）自动重试，默认最多 3 次。
3. **请求去重**：`MKCOL` 建目录结果缓存到内存，同一目录后续不再重复请求；备份流程本身只用 `ensureDirectory + PUT` 两步（不做多余的 exists 探测），把单次备份的请求数压到最低。

> 单次备份典型请求数：1（MKCOL，首次）+ 1（PUT `.tmp`）+ 1（MOVE）= 最多 3 次；若 MOVE 返回 409 再加 DELETE + MOVE（2 次）；服务器不支持 MOVE（405/501）时退化为 PUT 正式名，此时为 MKCOL + PUT `.tmp` + PUT 正式名。恢复：1（GET，若正式名 404 再尝试 `.tmp` / 旧 JSON）。单次测试连接：1（PROPFIND）。

## 4. 配置与存储

**非敏感配置**存进 `settings.json` 的 `webdav` 字段（复用 `SettingsStore.patch`）；**密码单独存 `flutter_secure_storage`**，`settings.json` 不落密码。

```jsonc
{
  "webdav": {
    "baseUrl": "https://dav.jianguoyun.com/dav/pomelo",
    "username": "...",
    "includeCredentials": false,   // 是否把插件登录凭证放进备份包
    "scope": {                  // 备份范围（用户勾选）
      "settings": true,
      "library": true,          // 媒体库（收藏/播放记录/队列依赖）
      "favorites": true,
      "history": true,
      "plugins": true,
      "playback": false,        // 播放队列
      "font": false             // 自定义字体
    },
    "restoreScope": {           // 上次恢复选定的范围，与 scope 独立
      "settings": false,
      "library": false,
      "favorites": false,
      "history": false,
      "plugins": false,
      "playback": false,
      "font": false
    }
  }
}
```

- 设置项读取沿用现有 `xxxFromStore(SettingsStore)` + `InitializerProvider` + `Notifier` 模式（如 `cache_limit.dart`），启动时注入。
- **范围字段**：`selectedSections` / `restoreSections` 分别持久化为 `scope` / `restoreScope`；`effectiveSections` / `effectiveRestoreSections` 在为空时按默认勾选补齐（默认除 `font` 外全选），并强制联动 `library`。
- **密码存储**：`flutter_secure_storage`（iOS Keychain / Android Keystore / 桌面端加密），键名如 `webdav_password`。UI 输入的密码只写入 secure storage，不回填明文展示（显示为「已设置」，可「修改/清除」）。
- **导出的备份包绝不含 WebDAV 账号密码**（本来也不在 `settings.json` 里，双重保险：序列化 `settings` 时仍剔除任何 `webdav` 键）。

## 5. 核心模块设计

新建 `lib/features/backup/`，分 data / domain / presentation：

```
lib/features/backup/
├── domain/
│   └── backup_manifest.dart      // 备份包结构、版本校验、序列化/反序列化
├── data/
│   ├── webdav_client.dart        // 纯 HTTP：PROPFIND/MKCOL/PUT/GET + 错误映射
│   ├── backup_archive.dart       // zip 打包/解包
│   ├── backup_repository.dart    // 按 scope 收集各 section → 组装包；解包 → 全量写回
│   ├── library_backup_sections.dart // 库内 section 与 SQLite 的双向转换
│   ├── backup_config.dart        // 非敏感配置读/写/校验（settings_store）
│   └── backup_secrets.dart       // 密码读写（flutter_secure_storage）
└── presentation/
    └── backup_settings_screen.dart // 配置表单 + 范围勾选 + 立即备份/恢复
```

职责划分：
- `WebDavClient`：只认 URL / 凭据 / 字节流，不碰业务。可单测（起本地 mock HTTP server）。
- `BackupRepository`：
  - `export(sections, includeCredentials)`：按勾选范围从 SQLite / 文件收集数据，生成 manifest 与 zip 条目；`settings` 剔除 `webdav`；`plugins` 默认把每条记录的 `auth` 置 null，`includeCredentials: true` 时保留。
  - `import(bundle, sections)`：解析 + 校验 `format` 版本 → 勾选且包内有的范围清空本地对应表后按备份数字 id 写回；未勾选的范围清空本地数据（`settings` 除外）→ 返回需重启提示。
  - 恢复前把将被覆盖的本地数据写入 `backup_restore_tmp/` 快照（库内 section 合并成一个 `library.json`，字体与插件 KV 目录各自复制），写失败时只回滚对应的失败项。
- 恢复后需**重启生效**（设置/插件在 main() 启动时读入内存）：恢复完弹提示「已恢复，重启应用后生效」，或提供「立即重启」（桌面可 `exit` 重进；移动端提示手动重开）。

## 6. 触发方式

仅做手动（评审确认）：

| 方式 | 说明 |
|---|---|
| 手动备份 | 设置页「立即备份」按钮 |
| 手动恢复 | 设置页「从远端恢复」，GET 最新一份、二次确认覆盖 |

（启动/定时自动备份不做。）

## 7. 关键流程

**备份**：校验配置（有 URL/账号/密码）→ `ensureDirectory('pomelo')`（逐段 MKCOL，已存在 405 容忍）→ `export(effectiveSections, includeCredentials)` 按范围组装 zip 包 → PUT `pomelo-backup-latest.zip.tmp` → MOVE 覆盖正式名（409 时先 DELETE 再重试；405/501 时退化为直接 PUT 正式名）→ 异步清理远端旧版 `pomelo-backup-latest.json`（含 `.tmp`）→ 结果 toast + 记录本次包含范围与时间。

**恢复**：校验配置 → `fetchLatest()` 下载并解析（`zip 正式名 → zip .tmp → 旧 JSON 正式名 → 旧 JSON .tmp`，都没有则提示 404）→ 弹出恢复范围选择（基于包内实际内容预选）→ 二次确认「将覆盖本地对应数据，且不可撤销」→ `restoreBundle(bundle, sections)` 全量写回（未勾选范围清空）→ 提示重启。

## 8. 安全与健壮性

- **密码存 `flutter_secure_storage`，不落 `settings.json`**；日志中不打印密码（用现有 `AppLogger` 时 `fields` 脱敏）。
- 备份包不含 WebDAV 账号密码（序列化 `settings` 时剔除 `webdav` 键）。
- 恢复是破坏性操作：必须二次确认，且**写回前先把当前本地数据做一次本地快照**（导出到 `backup_restore_tmp/`），给用户留后路。
- 版本不兼容：zip 包里 `format` 比当前高 → 拒绝恢复并提示升级 App；zip 包里 `format` 低于当前（< 4）→ 直接拒绝；非 zip 的旧版单 JSON 包（format 1）仍可读取并转成当前结构，format 高于 1 的旧包拒绝。
- 大文件/超时/断网：统一超时 + 可读错误，不静默吞异常（备份失败必须告知）。
- URL/凭据在 UI 上做基本校验（URL 合法性、非空）。

## 9. 实施拆分（建议顺序）

1. **P0 纯逻辑**：`WebDavClient` + `BackupRepository`（export/import，含 scope）+ `backup_manifest` + `backup_secrets`，含单测（本地 mock WebDAV）。
2. **P0 UI**：`backup_settings_screen` 表单（复用 `SettingsItem`/`GroupCard`/`showAppModal`）、范围勾选、立即备份/恢复；设置页加入口、router 加 `/settings/backup`。
3. **P1**：恢复前本地快照、恢复后重启提示。
4. **P0 依赖**：`flutter_secure_storage` 加入 `pubspec.yaml`（唯一新增依赖，专用于密码）。
5. 文档：`ARCHITECTURE.md` 扩展约定里补一条备份模块说明。

## 10. 遗留细节（实现时定）

1. 字体纳入备份为可选项（默认关闭）；若勾选，字体以原始二进制放进 zip 的 `fonts/` 目录（不再 base64 内联）。
2. 恢复是**全量语义**：勾选且包内有的范围清空本地后写回；未勾选的范围清空本地数据（`settings` 除外，且 `plugins` 只清表、`font` 清空字体目录），使设备状态与备份一致。
