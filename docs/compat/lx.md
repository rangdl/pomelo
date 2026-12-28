# LX 音源脚本兼容

实现位置：`lib/features/plugins/runtime/lx_compat.dart`，加密工具在 `lx_crypto.dart`。

## 目标

- 直接运行 LX 音源脚本，无需修改脚本源码。
- 把 LX 协议归一成宿主统一的 `getMediaSource` 导出，与 MusicFree 插件共用调用链。
- actions 只要求 `musicUrl`；`lyric` / `pic` 都不做——LX 脚本**只负责取链**，
  其余能力走其它格式的插件（见下）。

## 兼容进度

状态说明：✅ 已兼容　⚠️ 部分可用　❌ 未兼容　— 目标外。完成一项就更新本表。

| 能力 | 状态 | 当前情况 |
|---|---|---|
| 脚本识别与初始化（inited） | ✅ | 支持等待初始化、超时与失败上报 |
| `musicUrl` action | ✅ | 字符串或 `{ url }` 返回均可 |
| `lyric` action | — | 不做。LX 生态各源返回结构不统一（`{lyric, tlyric}` / `{lrc, translation}` / 裸字符串），宿主无法稳定归一；歌词走其它格式的插件 |
| `pic` action | — | 不做 |
| qualitys 128k / 320k / flac / flac24bit | ✅ | 宿主四档按 128k/320k/flac/flac24bit 映射，缺档自动降级 |
| `lx.request` method / headers / body / form | ✅ | 见「网络请求」 |
| `lx.request` timeout / formData / 取消 | ✅ | 支持 `timeout`、multipart `formData`、返回值取消请求 |
| 二进制响应 | ✅ | `resp.raw` 为真实字节；同时提供解码后的文本 |
| `lx.utils.buffer` | ✅ | from / bufToString |
| `lx.utils.crypto` | ✅ | md5 / aes-128/192/256-cbc/ecb / rsaEncrypt / randomBytes |
| `lx.utils.zlib` | ✅ | inflate（自动识别 gzip）/ deflate |
| currentScriptInfo / EVENT_NAMES / on / send / updateAlert | ✅ | — |
| `lx.env` | ⚠️ | 固定 `'mobile'`，桌面端脚本会走移动分支 |
| `lx.version` | ✅ | 2.0.0 |

## 识别与初始化

1. 先看是否调用了 `pm.definePlugin`：是则按 PM 插件处理（PM 优先）。
2. 否则反射 `module.exports`：存在函数即按 MusicFree 插件处理。
3. 否则检测 `__lx_requestHandler` 或 `__lx_initPayload`，存在即按 LX 脚本处理。
4. LX 脚本必须上报 `inited`；宿主等待初始化完成，超时或报错则加载失败。
5. 都不满足时报「无法识别的插件格式」。

## lx 协议

- `lx.on('request', handler)`：注册统一请求处理器。
- `lx.send('inited', payload)` / `lx.send('updateAlert', payload)`：初始化与更新提示。
- `lx.EVENT_NAMES`：事件名常量。
- `lx.currentScriptInfo`：脚本元信息，包含原始源码（部分脚本会校验源码原文）。
- `lx.env`：运行环境标识，当前固定为 `'mobile'`（官方桌面端为 `'desktop'`）。
- `sources` 声明支持两种形态：`['kw', 'kg']` 数组，或 `{ kw: { qualitys, actions }, ... }` 对象。

## 网络请求

`lx.request(url, options, callback)` 复用宿主统一的 XHR 通道（`lx_compat.dart` 的
`__lx_do_request` 走 `XMLHttpRequest`，Dart 侧实现在 `plugin_worker.dart` 的 XHR 桥），
**不再有专用的 `LxHttp` 消息通道**，因此与 MusicFree 插件共享同一套 formData、超时、
取消与 charset 解码能力：

- 缺省补桌面 Chrome UA，部分接口会校验。
- `options.form` 编码为 `x-www-form-urlencoded`；对象形式的 `body` 序列化为 JSON 并补 `Content-Type`。
- `options.formData` 编码为 `multipart/form-data`，支持字符串、`Uint8Array` 与 `{ buffer, filename, contentType }`。
- `Uint8Array` 请求体以 base64 传给宿主，避免编码破坏。
- `options.timeout` 由宿主执行，超时回调 `ETIMEDOUT: 请求超时`；传 `0` 或不传按 30s 兜底。
- 返回值为取消函数：调用后中止请求且不再回调。
- 回调签名为 `(err, resp, body)`；请求失败保证回调一个 `Error`。
- `resp` 字段：`statusCode`、`statusMessage`、`headers`、`bytes`、`raw`（真实字节）、`body`。
- `body` 文本按响应 `Content-Type` 的 charset 解码（支持 GBK / GB18030 等）；未声明或声明错误时先按 UTF-8，失败再尝试 GBK。
- `body` 会尝试 `JSON.parse`，失败时保留文本。

重定向固定最多跟随 5 次；代理与证书控制未实现。

## 工具

### lx.utils.crypto

经宿主桥 `call({target:'crypto', op, args})` 交给回调服务 isolate 的
`LxCrypto`（`pointycastle`）：

- `md5(input)`：返回十六进制字符串。
- `aesEncrypt(input, mode, key, iv)` / `aesDecrypt(...)`：支持 `aes-128-cbc`、`aes-128-ecb`（含 PKCS7 与 NoPadding 变体），输入输出为字节数组。
- `rsaEncrypt(input, key)`：支持 PEM 公钥（X.509 包装或裸 PKCS#1），返回字节数组。
- `randomBytes(size)`：使用 `Random.secure`，返回字节数组。

### lx.utils.buffer

- `buffer.from(input, encoding)`：支持字符串与字节输入。
- `buffer.bufToString(buf, format)`：`base64`、`hex`，默认按 UTF-8 解码。

### lx.utils.zlib

经宿主桥 `call({target:'zlib', op:'inflate'|'deflate', args})` 交给
`dart:io` 内置 codec，入参出参均为字节数组：

- `zlib.inflate(input)`：自动识别 zlib 与 gzip（`0x1f 0x8b`）。
- `zlib.deflate(input)`：zlib 压缩。
- 失败时返回 rejected Promise，错误信息透传。
- 兼容层基于 `dart:io` 提供 `inflate` / `deflate`；官方桌面版也提供 zlib，官方文档未在 zlib 条目单独标注移动版限制，是否与目标版本一致需按实际版本核对。

## 导出包装

初始化完成后，`LxCompat` 生成与自有格式同形的导出：

- 公共字段：`platform`、`version`、`author`、`description`、`sourceKeys`、`compat: 'lx'`。
- `getMediaSource(musicItem, quality)`：从 `musicItem.sourceKey` 选择音源（宿主在调用前写入该公开字段），调用脚本的 `musicUrl` action；脚本返回字符串或 `{ url }` 均可。
- `getLyric` **不导出**：LX 脚本只负责取链。`supportedMethods` 固定为 `['getMediaSource']`，歌词兜底链会直接跳过 LX 插件去找声明了 `getLyric` 的其它插件。
- 音质降级：宿主 `low/standard/high/lossless` 映射为 `128k/320k/flac/flac24bit`，按 `flac24bit > flac > 320k > 128k` 逐级降档；声明了非常规音质名时退回脚本声明的第一项。
- 曲目字段归一：`cleanItem` 剔除宿主内部标记，`normalizeItem` 补齐 `songmid`/`hash`/`name`/`singer`/`albumName`/`interval` 别名，兼容跨插件兜底传入的曲目。
- 若脚本上报了 `updateAlert`，`updateUrl` 会作为 `srcUrl` 返回。

## 已知差异

- `lx.utils.crypto` 的 AES 按 key 长度支持 128/192/256 位（CBC/ECB，含 PKCS7 与 NoPadding）；官方文档只列出 `aesEncrypt` / `md5` / `randomBytes` / `rsaEncrypt`，本运行时额外提供 `aesDecrypt`（扩展能力）。SHA、DES 不在官方 API 内，本运行时也不额外提供。
- `lx.env` 固定为 `'mobile'`（官方移动版即 `mobile`，桌面版为 `desktop`）；依赖桌面端分支的脚本会走移动端逻辑。`env` 是字符串，`env?.platform` 在官方与本运行时都取不到值。
- `lx.request` 未实现代理与证书控制，重定向固定跟随 5 次。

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

- `lx_compat_http_test.dart`：`lx.request` 的参数编码、响应结构与错误回调。
- `lx_http_binary_test.dart`：二进制响应、multipart formData、timeout、取消与 zlib。
- `offline_plugin_formats_test.dart`：用 `lxFixtureScript`
  （`test/fixtures/fixture_scripts.dart`）验证音源声明、参数传递与音质降级
  （离线，不联网）。
- 初始化失败先看脚本是否 `send('inited')`，以及是否依赖未实现的 `lx.utils` 能力。
