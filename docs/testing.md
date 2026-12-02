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
| `test/fixtures/musicfree-fixture.js` | MusicFree 兼容层：固定曲目 + 参数回显 |
| `test/fixtures/lx-fixture.js` | LX 兼容层：多音源声明 + md5 签名回显 |
| `test/fixtures/pm-fixture.js` | PM v1：声明解析 + Page 契约 + 榜单 |
| 各 `_test.dart` 内的内联字符串 | 针对单个行为的极小合成脚本 |

`test/fixtures/` 下的三个脚本同时被 `integration_test/plugin_formats_test.dart`
通过 pubspec assets 打进安装包，用于真机验证「原生库能跑通 JS + 宿主桥接」，
同样是离线合成数据。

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
