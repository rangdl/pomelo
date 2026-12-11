# 测试指南

## 运行全部单元测试

```bash
source ./env.sh   # 提供 FLUTTER_HOME 等本机路径
flutter test
```

## 原生库怎么找（通常无需手动设置）

插件运行时基于 QuickJS 的 FFI 原生库。`flutter test` 不会走 Flutter 的桌面打包流程
（不执行插件 CMake、不把动态库拷到工作目录），所以 `_openTestLib` 会按以下顺序自动查找
（见 `packages/quickjs_engine/lib/quickjs/ffi.dart`）：

1. 环境变量 `LIBQUICKJSC_TEST_PATH` 指定的路径（显式覆盖，优先级最高）；
2. `packages/quickjs_engine/native/build/`（手动 `cmake` 构建的产物，含 `Release`/`Debug` 子目录）；
3. Flutter 桌面构建输出：`build/windows/x64/quickjs_engine_native/{Release,Debug}/`、
   `build/windows/x64/runner/{Release,Debug}/`。

也就是说，只要本机 `flutter run -d windows` / `flutter build windows` 成功过一次，
`flutter test` 就能直接复用那份 DLL，**不需要设置环境变量**。都不存在时报错会给出构建指引。

## 首次构建原生库（可选）

如果从未在本机构建过桌面版，也可以单独编译一份原生库：

```bash
cd packages/quickjs_engine/native
cmake -B build && cmake --build build
```

产物在 `packages/quickjs_engine/native/build/` 下，会被自动命中。也可以不构建，
直接跑一次 `flutter build windows` 复用其产物。

## 插件测试一律用自写脚本

`flutter test` 在 CI 与本地都**不访问真实外网**。插件相关用例的脚本全部是
自写的：

| 位置 | 用途 |
|---|---|
| `test/fixtures/fixture_scripts.dart` | 三个格式的脚本常量：MusicFree / LX / PM v1 |
| `test/fixtures/fixtures.dart` | 按文件名取脚本的入口（`readFixture`） |
| 各 `_test.dart` 内的内联字符串 | 针对单个行为的极小合成脚本 |

三个格式的脚本以 **Dart 常量内联**在 `fixture_scripts.dart` 里，内容与原先的
`.js` 文件逐字节一致（MusicFree：固定曲目 + 参数回显；LX：多音源声明 + md5
签名回显；PM v1：声明解析 + Page 契约 + 榜单）。

**不要**把它们挪回 `pubspec.yaml` 的 `assets:`。那样会让测试夹具无条件进入
正式安装包——`assets:` 是发布产物的内容，没有「仅测试」的开关。集成测试
`integration_test/plugin_formats_test.dart` 直接 import 这些常量，随
`libapp.so` 进包，不依赖 assets，正式包因此不含任何测试夹具。

```bash
flutter test        # 全量，不联网，CI 用的就是这条
```

**为什么不用第三方真实插件做测试**：它们依赖外部后端（域名、限流、会员权限、
上游改版），结果不可复现，无法作为回归门槛；而且真实音源脚本是第三方版权
代码，不适合随仓库和安装包分发。真实音源的可用性属于外部依赖，手工验证即可。

### 本地 mock 的 scripts 用例

以下四个文件名字里带 `scripts`，但**只连 127.0.0.1 上的本地 mock
server，不触网**：

- `lx_compat_http_test.dart`
- `lx_http_binary_test.dart`
- `musicfree_compat_contract_test.dart`
- `quality_compat_test.dart`

它们依赖 QuickJS 原生库，但不需要网络。

## 架构约束测试

`test/architecture/layer_rules_test.dart` 把 `ARCHITECTURE.md` §1.1 的分层规则
变成可执行检查：`shared/` 不得依赖 `features/`、`domain/` 与 `data/` 不得依赖
上层、只有 `compat/` 可读写 `Track.raw`、页面层不得裸比 `MediaQuery` 尺寸、
不得使用 `StateProvider`。

它直接读 `lib/` 下的源码文本、解析 import 语句，不启动分析器，几秒钟跑完。
**违反时失败信息会直接列出文件与行号**，按提示改依赖方向，不要改测试绕过。
需要新增规则时，先写测试并确认它在当前代码上为红，再接代码。

```bash
flutter test test/architecture   # 只跑分层规则
```

## 测试约定

- **新增测试一律不得联网**：需要 HTTP 时用 `HttpServer.bind(loopbackIPv4, 0)`
  起本地 mock，并在测试里 `HttpOverrides.global = null` 放开回环请求。
  `flutter_test` 默认把所有 HTTP 变成 400，所以本地 mock 也必须清这个覆盖。
- 需要插件脚本时，用 `test/fixtures/` 下的自写脚本或测试内联字符串，
  **不要把第三方真实插件放进 `test/`、`scripts/` 或 pubspec assets**。
- 纯逻辑回归测试（代次守卫、备份回滚、日志缓冲等）放 `test/` 对应 feature 目录，
  不依赖外网与真实播放器。
- 依赖 QuickJS 原生库的测试（`PomeloPluginRuntime` / `QuickJsRuntime`）必须能
  在 CI 通过：`analyze.yml` 会在测试前编译 `packages/quickjs_engine/native/build/`。

## 需要 Windows 真机验证的项目

以下几项依赖 Windows 原生接口，**在 Linux/macOS 上跑不通也无法自动测**。
改动相关代码后必须在 Windows 主机上手工回归一次，并在提交信息里写明
「已真机验证」或「未验证」：

| 项目 | 怎么验 |
|---|---|
| Windows 媒体控制（`packages/audio_service_win`） | 播放一首歌 → 按键盘媒体键（播放/暂停/上一首/下一首）→ 打开系统音量浮层看媒体卡片 → 在卡片上拖进度条 |
| 切歌时封面不闪烁 | 连续切 5 首，观察媒体卡片封面是否每秒闪一次 |
| 任务栏 / 开始菜单身份一致 | 固定到任务栏后看图标与媒体卡片是否同名同图标 |
| Windows N 版降级 | 无媒体组件的系统上不应崩溃，播放照常（SMTC 静默不可用） |

**已验证**（2026-12-10）：媒体键、控制中心、任务栏媒体卡片、封面均正常，
切歌不闪。验证中发现进度条不可拖拽，根因是 `MediaItem.duration` 从未回填
引擎解析出的真实时长（见 `docs/optimization-backlog.md` A6）；已修复，
**修复后尚未再上真机确认拖拽**——下次在 Windows 上跑时优先验这条。

## 需要真机 / 真实音源才能验证的项目

| 项目 | 怎么验 |
|---|---|
| 逐字歌词（网易云 YRC） | 用网易云插件播一首有逐字歌词的歌 → 当前行应逐字变亮。**需真实账号与网络**，单测只覆盖格式转换 |
| 逐字歌词（酷狗 KRC） | 同上；酷狗翻译只存在于 KRC 的 `[language:]` 字段里，顺带确认翻译能出来 |
| 响度归一（`dynaudnorm`） | 设置 → 播放 → 打开「响度归一」→ 播两首电平差很大的歌，听音量是否被拉平。单测只证明 `af` 字符串拼得对，**滤镜能否被 libmpv 加载没验证过**；加载失败表现为「开关开着但没效果」 |
| Windows 托盘 | 设置里开启「关闭到托盘」→ 关窗 → 托盘应出现图标 → 右键有「显示主窗口 / 退出」→ 点「退出」进程真的结束且托盘图标消失 |
| Windows 任务栏进度 | 播放一首需要缓冲的网络曲 → 任务栏图标上应出现进度条 → 出声后消失 |
| 插件仓测试 | `cd packages/pomelo-plugin && npm run test:netease`（另有 `kugou.test.mjs`）。这些用本地 mock，不联网 |

逐字转换的正确性靠插件仓单测锁住（`test/netease.test.mjs`、`test/kugou.test.mjs`），
但「真实接口返回的字段名是否如预期」只能上真机确认——mock 是按调研结论写的。

`packages/audio_service_win/windows/CMakeLists.txt` 刻意**没有**用
`apply_standard_settings`：Flutter 模板会给它加 `_HAS_EXCEPTIONS=0`，
而该插件的 SMTC 实现依赖 `try/catch` 捕获 `winrt::hresult_error`。
改这块之前先读 `packages/audio_service_win/README.md`。

同一文件还要求 **C++20**（不是 17）：MSVC 14.52 移除了
`<experimental/coroutine>`，C++/WinRT 在 C++17 下会包含它并触发
`error C2338: STL1011`。本机旧版 MSVC 编得过不代表 CI 能过——
Windows 构建失败时先看是不是这个错误。
