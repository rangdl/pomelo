# pomelo

Flutter 跨平台音乐播放器：音源全部来自可插拔插件（兼容 MusicFree 插件格式与
LX 音源脚本），支持 Windows 桌面与 Android。

## 环境要求

| 组件 | 版本 | 路径 |
|---|---|---|
| Flutter | 3.47.9 stable (Dart 3.13.7) | `/opt/flutter` |
| JDK | 17 | `/usr/lib/jvm/java-17-openjdk-amd64` |
| Android SDK | Platform 36 / build-tools 36.0.0 / NDK 28.2 | `/opt/android-sdk` |
| Gradle | 9.3.1 | wrapper 内置 |
| Visual Studio | 2022（含 C++ 桌面开发） | 仅 Windows 构建需要 |

## 快速开始

```bash
# Windows 桌面
flutter run -d windows

# Android 真机
source ./env.sh          # 载入 Flutter / Android / 镜像环境变量
flutter doctor           # 应显示 Android toolchain ✓、真机 ✓
flutter run
```

插件 JS 运行在**独立 Isolate** 中的 QuickJS 引擎里，原生桥接库需先编译一次：

```bash
cmake -S packages/quickjs_engine/native -B packages/quickjs_engine/native/build
cmake --build packages/quickjs_engine/native/build --config Release
```

`flutter test` 里的插件脚本测试需要该原生库。加载器会自动查找
`packages/quickjs_engine/native/build/` 与 Flutter 桌面构建输出目录，
本机成功 `flutter run`/`build` 过一次即可直接跑测试；需要指定其它位置时再用
`LIBQUICKJSC_TEST_PATH` 覆盖。

## 常用命令

```bash
flutter analyze                    # 静态检查
flutter test                       # 单元测试
flutter run -d windows             # 运行 Windows 桌面版
flutter build windows              # 构建 Windows 桌面版
flutter build apk --debug          # 构建 debug APK
flutter build apk --release        # 构建 release APK（需配置签名）
flutter build apk --split-per-abi  # 按 ABI 拆分，体积更小
adb devices                        # 查看已连接设备
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

> 运行测试前请先阅读 [docs/testing.md](docs/testing.md)：插件运行时依赖 QuickJS
> 原生库，加载器会自动查找包内 `native/build/` 与 Flutter 桌面构建输出目录；
> 需要指定其它位置时再用 `LIBQUICKJSC_TEST_PATH` 覆盖。

debug 模式下 `flutter run` 支持热重载：终端按 `r` 热重载、`R` 热重启、`q` 退出。

桌面端全局快捷键：空格播放/暂停、`←`/`→` 快退/快进 5 秒、`Ctrl+←`/`Ctrl+→`
上一首/下一首、`M` 静音、`Ctrl+F` 搜索、`Esc` 返回。

## CI 与发布

两个 workflow 各司其职：

- `.github/workflows/analyze.yml`：静态分析 + 格式检查 + 单元测试，
  只在 PR 与手动触发时跑（推 main 不跑，提交前本地自检）。
- `.github/workflows/releases.yml`：tag 或手动触发时三平台构建。

`.github/workflows/releases.yml` 负责三平台构建：

- **Android**：release APK（debug 签名，可直接安装）。按 ABI 拆成两个包：
  `arm64-v8a`（现代手机，绝大多数设备选这个）与 `armeabi-v7a`（老设备、
  部分电视盒子）。不再出三 ABI 合一的胖包——那会让每个用户多下 60 MB。
- **iOS**：`flutter build ios --no-codesign` 后打包成未签名 IPA
- **Windows**：release 目录压缩包

打 `v*` tag 时额外创建 GitHub Release，产物为固定文件名
（`pomelo-android-arm64-v8a.apk` / `pomelo-android-armeabi-v7a.apk` /
`pomelo-ios-unsigned.ipa` / `pomelo-windows.zip`），
发布后自动通知巨魔源（`rangdl/trollstore-source`）刷新。

通知巨魔源需要仓库 secret `TROLLSTORE_DISPATCH_TOKEN`：一个对
`rangdl/trollstore-source` 具备 `contents:write`（或 `actions:write`）权限的
fine-grained PAT。未配置时该步骤自动跳过，不影响构建与发布。

## 网络说明

当前网络无法直连 `dl.google.com` / `maven.google.com` / `services.gradle.org`，因此：

- Maven 依赖走腾讯镜像（见 `android/build.gradle.kts`、`android/settings.gradle.kts`）
- Gradle 发行版走腾讯镜像（见 `android/gradle/wrapper/gradle-wrapper.properties`）
- Pub 包与 Flutter 引擎走官方源（pub.dev / storage.googleapis.com）。`env.sh`
  刻意不设 `PUB_HOSTED_URL` / `FLUTTER_STORAGE_BASE_URL`，避免 `pubspec.lock`
  的包地址在镜像与官方之间来回漂移。

## 工程结构

```
lib/                        # Dart 源码（app / shared / features 分层）
android/                    # Android 原生工程（包名 io.github.rangdl.pomelo）
windows/                    # Windows 桌面工程
packages/quickjs_engine/ # 内置 QuickJS JS 引擎（含原生桥接源码）
test/                       # 单元测试
test/fixtures/              # 自写的插件测试脚本（离线，随 assets 打进真机测试包）
integration_test/           # 真机集成测试
env.sh                      # 本机环境变量脚本
```

架构与 UI 约定见 [ARCHITECTURE.md](ARCHITECTURE.md)、[UI_DESIGN.md](UI_DESIGN.md)。
