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

## 真实脚本集成测试

`test/scripts/` 下有且仅有 **三个**用例会访问真实外网：

| 文件 | 联网方式 |
|---|---|
| `real_scripts_test.dart` | 先 `_reachable()` 做 DNS+TCP 探测，再请求星海后端 |
| `lx_fallback_test.dart` | 同上 |
| `musicfree_plugins_test.dart` | 逐个插件探测域名后再搜索/取链 |

- 域名不可达时测试会 `markTestSkipped`；
- 域名可达但上游接口返回 5xx / 超时属于**外部抖动**，不是代码缺陷。
  这类失败可重跑，或单独排除：

```bash
flutter test $(find test -name '*_test.dart' \
  | grep -vE 'scripts/(real_scripts|lx_fallback|musicfree_plugins)_test\.dart')
```

> **CI 用的是同一条排除规则**（见 `.github/workflows/analyze.yml`）。

### 不要误排除：本地 mock 的 scripts 用例

以下四个文件名字里带 `scripts`，但**只连 127.0.0.1 上的本地 mock
server，不触网**，必须留在 CI 里：

- `lx_compat_http_test.dart`
- `lx_http_binary_test.dart`
- `musicfree_compat_contract_test.dart`
- `quality_compat_test.dart`

它们依赖 QuickJS 原生库，但不需要网络；误排除会让这部分逻辑失去回归保护。

## 测试约定

- 涉及真实外网的用例必须先用 `_reachable(host)` 探测，不可达即跳过。
- **新增测试默认不得联网**：需要 HTTP 时用 `HttpServer.bind(loopbackIPv4, 0)`
  起本地 mock，并在测试里 `HttpOverrides.global = null` 放开回环请求。
  `flutter_test` 默认把所有 HTTP 变成 400，所以本地 mock 也必须清这个覆盖。
- 纯逻辑回归测试（代次守卫、备份回滚、日志缓冲等）放 `test/` 对应 feature 目录，
  不依赖外网与真实播放器。
- 依赖 QuickJS 原生库的测试（`PomeloPluginRuntime` / `QuickJsRuntime`）必须能
  在 CI 通过：`analyze.yml` 会在测试前编译 `packages/quickjs_engine/native/build/`。
