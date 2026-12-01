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

`test/scripts/` 下的 `real_scripts_test.dart`、`lx_fallback_test.dart`、
`musicfree_plugins_test.dart` 会访问真实外网音源接口：

- 域名不可达时测试会 `markTestSkipped`；
- 域名可达但上游接口返回 5xx / 超时属于**外部抖动**，不是代码缺陷。
  这类失败可重跑，或单独排除：

```bash
flutter test $(find test -name '*_test.dart' | grep -vE 'scripts/(real_scripts|lx_fallback|musicfree_plugins)')
```

## 测试约定

- 涉及真实外网的用例必须先用 `_reachable(host)` 探测，不可达即跳过。
- 纯逻辑回归测试（代次守卫、备份回滚、日志缓冲等）放 `test/` 对应 feature 目录，
  不依赖外网与真实播放器。
