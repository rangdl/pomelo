# MusicFree 插件兼容

实现位置：`lib/features/plugins/runtime/musicfree_compat.dart`。

## 目标

- 直接加载 MusicFree 上游插件源码，不为兼容改动插件文件。
- QuickJS 运行时只提供 `fetch` 与 JS 标准内建对象，npm 依赖通过运行时模块表按需提供。
- 插件以 CommonJS 形式执行：`module` / `exports` / `require` / `console` / `env`。

## 音质档位

宿主四档与 MusicFree 官方值一一对应，直接作为 `getMediaSource(item, quality)` 的第二个参数：

| 宿主 | 传给 MusicFree |
|---|---|
| `low` | `low` |
| `standard` | `standard` |
| `high` | `high` |
| `lossless` | `super` |

对应 LX 音源的 `128k/320k/flac/flac24bit` 映射见 [lx.md](lx.md)。

## 音源 key 的传递

`getMediaSource` / `getLyric` 的签名与 MusicFree 完全一致（只有 `musicItem`、`quality`），
**不传第三个参数**。宿主需要指定音源时，把 key 写进条目的公开字段 `musicItem.sourceKey`：

- 自有格式插件读 `musicItem.sourceKey` 即可按源选路，不需要也可以忽略；
- LX 包装插件用它 `resolveKey`，且不会把它透传给 LX 脚本的 `musicInfo`；
- 宿主模型 `Track` 用自己的 `pluginId` / `sourceKey` / `identity` 字段保存归属与去重信息，
  `raw` 保存插件原始条目；调用插件前由兼容层还原条目，旧版遗留的
  `_pluginId` / `_sourceKey` / `_identity` 标记会被剥离，不会下发。

## 兼容进度

状态说明：✅ 已兼容　⚠️ 部分可用　❌ 未兼容　— 目标外。完成一项就更新本表。

| 能力 | 状态 | 当前情况 |
|---|---|---|
| 加载（CommonJS / parcel default） | ✅ | 运行时包装 + 导出归一化 |
| 基础元信息 | ✅ | platform / version / author / description / srcUrl |
| API 方法 | ✅ | 对齐 MusicFree 官方 14 个方法（`plugin.d.ts` 的 `IPluginDefine`）；不提供 `getSearchSuggestions` / `getArtistInfo`（Pomelo 曾自扩，已移除） |
| 音质档位 low / standard / high / super | ✅ | 宿主四档按 low/standard/high/super 传给插件 |
| 条目 `platform` 字段 | ✅ | 与官方 `resetMediaItem` 一致：曲目/歌单/专辑/歌手/标签产出时写入来源插件 platform，下发插件时保留。歌词候选（`LyricCandidate`）没有 platform 字段 |
| 条目自带直链兜底 | ✅ | 插件无 `getMediaSource` 或取链失败时，按 `qualities[quality].url`（含降档）→ `url` 取直链 |
| `require("axios")` / `require("he")` | ✅ | 见「已提供模块」 |
| `require("crypto-js")` | ⚠️ | 仅 MD5（`CryptoJS.MD5(x).toString()` 场景） |
| `require("cheerio")` | ❌ | **不再提供空桩**：可加载，`cheerio.load(html)` 或直接 `$(html)` 都抛明确错误（空桩会静默返回空结果，排查成本高） |
| dayjs / big-integer / qs / webdav | ❌ | 暂缓，用到再补 |
| 全局 fetch / btoa / atob / console / setTimeout / setInterval | ✅ | setInterval 由兼容层补齐 |
| 全局 URL / URLSearchParams / Buffer / TextEncoder / TextDecoder / AbortController | ⚠️ | TextEncoder / TextDecoder 已垫；`URL` 显式传 `undefined`（QuickJS 无）；其余 ❌，相关插件会 ReferenceError |
| env（getUserVariables / os / appVersion / lang） | ✅ | `lang` 固定 `zh-CN`；`os` 固定 `android`；`appVersion` 取真实应用版本 |
| `process` 全局 | ✅ | 沙箱形参与官方一致，注入 `{platform, version, env}` |
| `userVariables` 配置 | ✅ | 反射定义 → 插件设置页填写 → 加载时注入 `env.userVariables` |
| 歌词 translation | ✅ | 返回 `{rawLrc/lrc, translation}`，宿主按时间戳对齐后同步显示 |
| 歌词 `lrc` URL | ✅ | 官方已废弃的 `lrc` 字段若为 http(s) 地址，宿主先下载再解析 |
| 条目自带歌词 | ✅ | 与官方一致：`rawLrc` / `lrc` / `lyric` 优先于插件 `getLyric`；歌词搜索的条目自带歌词时直接物化，否则用它调 `getLyric` |
| `supportedSearchType` | ⚠️ | 反射后裁剪搜索类型，UI 只展示插件支持的类型；未声明 = 不限制。**仍按旧协议识别 `sheet`**：上游 2026-12 已把搜索类型改为 `playlist`，且出站时对旧插件换发 `sheet`；当前实现未做归一，插件声明 `playlist` 会被过滤，`search` 出站仍传 `sheet` |
| `defaultSearchType` | ✅ | 切换插件时按插件声明选中搜索类型，未声明回退 `music` |
| `lyric` 搜索类型 | ✅ | 官方协议里 `data` 是 `IMusicItem[]`（歌曲条目）：宿主映射成歌词候选，选中后带原始条目调 `getLyric` 取词 |
| `getRecommendSheetTags` 结构 | ✅ | 兼容 `{pinned, data:[{title,data:[tag]}]}` / 平铺 / 裸数组，标签带 `_group`，UI 按分组展示 |
| 歌单/推荐方法新名 | ❌ | 仍只调用旧名 `getMusicSheetInfo` / `importMusicSheet` / `getRecommendSheetTags` / `getRecommendSheetsByTag`；上游新名 `getPlaylistInfo` / `importPlaylist` / `getRecommendPlaylistTags` / `getRecommendPlaylistsByTag` **未做别名**，只导出新名的插件会报方法不存在 |
| `cacheControl` / `maxAge` | ⚠️ | `cacheControl` 反射并持久化，`no-store` 时跳过宿主链接缓存；上游新增的 `maxAge` 未读取，缓存时长仍由宿主决定 |
| `hints` | ✅ | 反射并持久化，导入歌单/单曲面板展示各插件的提示 |
| `primaryKey` | — | 官方运行时代码同样未消费，仅作声明；宿主传完整条目，无影响 |
| 取链返回 `userAgent` / `quality` / `maxAge` / `loudness` / `peak` | ⚠️ | `userAgent` 写回 headers 并带进缓存，`quality` 回填用于展示；上游新增的 `maxAge`（替代已弃用的 `cacheControl`）与 `loudness` / `peak` 未读取或使用 |
| `getMusicComments` 的 `isEnd` | ✅ | 透传分页信号，不再用「空页」猜结束 |
| 评论字段 | ⚠️ | 按官方 `ICommentItem` 渲染：`nickName` / `avatar` / `comment` / `like` / `location` / `replies`，时间只兜底 `createAt` / `createTime` / `time`（毫秒）；上游新增的 `createdAt` 未作兜底，新插件评论会缺时间 |
| 歌词结构 | ⚠️ | 仍只读 `lyric` / `rawLrc` / `lrc` 字符串与 `translation`（别名 `trans` / `tlyric`）、`romanization`（别名 `roma` / `romalrc`）、`wordByWord`（别名 `wordByWordLrc`）；上游 2026-12 返回结构化 `lines` 与歌词搜索条目的 `rawLrcTxt` 时未解码，可能得到空歌词或丢逐行/逐字信息 |
| 插件错误码传递 | ✅ | 非 PM 插件异常序列化 `{message, code, retryable}`，宿主还原为 `PluginCallException`；MusicFree 插件抛 `AUTH_EXPIRED` 同样能触发续期 |
| 单次调用超时 | ✅ | 宿主超时保护 |
| 取链失败重试 | ✅ | 与官方一致：失败后隔 150ms 重试一次，再进入兜底链 |
| 插件 `appVersion` 版本门槛 | ❌ | 官方用 `satisfies()` 拒绝加载不兼容插件；宿主不校验，装了也照常加载 |

## 装载流程

1. `LxCompat.prelude` 建立 `__pluginModule`、`__pluginModules`、`__pluginRequire`、`__pluginConsole`、`__pluginEnv`。
2. `MusicfreeCompat.bootstrap` 向模块表注册 `axios`、`he`。
3. 插件源码包进 `(function(module, exports, require, console, env){ ... })` 执行；顶层异常写入 `__lx_loadError`，不会直接中断加载。
4. `MusicfreeCompat.normalizeExports` 处理 parcel 产物：顶层没有函数、但 `default` 是对象时，把 `default` 的属性铺平到 `module.exports`。
5. 反射 `module.exports` 上的函数作为 `supportedMethods`；没有任何函数时，继续按 LX 音源脚本识别。

`require` 只开放显式注册的模块，未注册时抛错并列出当前可用模块。

## 已提供模块

### axios

基于 `fetch` 的 Promise 垫片，覆盖 MusicFree 插件常用子集：

- 入口：`axios(config)`、`axios.request`、`get/delete/head/options(url, config)`、`post/put/patch(url, data, config)`、`axios.default = axios`。
- URL 与参数：`baseURL` 拼接；`params` 支持数组、对象（JSON 序列化）与 `Date`（ISO 字符串）。
- 请求体：字符串原样发送；对象自动 `JSON.stringify` 并补 `Content-Type: application/json`。
- 响应结构：`{ data, status, statusText, headers, config, request: null }`。
- 状态校验：默认 2xx 通过，可用 `config.validateStatus` 覆盖；非 2xx 抛出 `isAxiosError` 且带 `response`。
- 超时：`config.timeout` 触发后抛 `ECONNABORTED`。
- `responseType: 'text'` 保留原始文本，其余情况尝试 `JSON.parse`，失败则保留原文。

未实现：`axios.create`、拦截器、取消、上传/下载进度、`responseType: 'arraybuffer'`、`withCredentials` 等。需要时在 `bootstrap` 内扩展。

### he

- `decode` / `unescape` / `decodeStrict`：通过宿主桥 `call({target:'crypto', op:'heDecode'})` 调用回调服务 isolate 的 `package:html` HTML5 tokenizer，覆盖全部命名实体与数字实体。
  - 无 `&` 的文本直接返回，不进入解析。
  - 真实 `<` / `>` 先转义，避免被当作标签解析掉；未知实体原样保留。
- `encode` / `escape` / `encodeStrict`：本地实现，仅转 `& < > " '`，非 ASCII 字符保持原样（与 `he` 默认行为一致）。
- 未实现 `he.decode(value, options)` 的第二参数（attribute 模式）。

### env 与 console

- `env`：`appVersion`、`os`、`userVariables`、`getUserVariables()`。
- `console.log/info/warn/error` 实际走 `push('log', ...)`（prelude 把 console 换成了 `__lx_console`，`tag: 'lx'`），不占用插件调用返回值。

## 新增模块

1. 纯 JS 模块：在 `MusicfreeCompat.bootstrap` 内给 `__pluginModules[name]` 赋值。
2. 需要宿主能力的模块：JS 侧通过 `call({target, op, args})`（同步）或 `callAsync(...)`（异步）调用，Dart 侧在 `lib/features/plugins/runtime/engine/bridge_isolate.dart` 的 `_BridgeRouter` 中按 `target/op` 分发。
3. 同步桥只能返回可 JSON 序列化的值；耗时操作不要放在同步桥里，避免阻塞引擎线程与回调服务 isolate。

## 测试与排查

本机已按 [docs/testing.md](../testing.md) 构建过 QuickJS 原生库时，直接运行：

```bash
flutter test test/scripts
```

需要显式指定原生库时（`.dylib` / `.so` / `.dll` 按平台替换），设置环境变量后运行：

```bash
export LIBQUICKJSC_TEST_PATH="<项目>/packages/quickjs_engine/native/build/libquickjs_c_bridge_plugin.dylib"
flutter test test/scripts
```

- `musicfree_compat_contract_test.dart` 覆盖 CommonJS 包装、导出归一化与反射。
- `offline_plugin_formats_test.dart` 用 `musicFreeFixtureScript`
  （`test/fixtures/fixture_scripts.dart`）覆盖加载、搜索、取链与参数传递
  （离线，不联网）。
- 仓库**不再内置第三方真实音源插件**：它们依赖外部后端、版权归属第三方，
  不适合作为测试与分发的固定内容。真实插件的兼容性靠手工安装验证。
- 取链失败若是上游 403/503/404，通常与兼容层无关，先看插件日志与接口状态。
- `require("x") is not available`：模块未注册。
- 插件方法读不到：检查是否需要 `normalizeExports`（parcel 的 `default` 导出形态）。
