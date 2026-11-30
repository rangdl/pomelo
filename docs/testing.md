# 测试指南

## 运行全部单元测试

```bash
source ./env.sh   # 提供 FLUTTER_HOME 等本机路径
export LIBQUICKJSC_TEST_PATH=$PWD/modules/quickjs_engine/native/build/libquickjs_c_bridge_plugin.so
flutter test
```

## 为什么必须设置 `LIBQUICKJSC_TEST_PATH`

插件运行时基于 QuickJS 的 FFI 原生库。`flutter test` 直接跑时，Dart 找不到
`libquickjs_c_bridge_plugin.so`（Android）/`.dylib`（macOS）/`.dll`（Windows），
所有依赖插件运行时的测试都会失败。

不设置该变量时的报错会明确提示如何构建与设置（见
`modules/quickjs_engine/lib/quickjs/ffi.dart` 的 `_openTestLib`），不再是裸的
`cannot open shared object file`。

## 首次构建原生库

```bash
cd modules/quickjs_engine/native
cmake -B build && cmake --build build
```

产物在 `modules/quickjs_engine/native/build/` 下。之后设 `LIBQUICKJSC_TEST_PATH`
指向它即可，无需每次重建。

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
