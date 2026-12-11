# audio_service_win（vendored）

Windows 的系统媒体控制（SMTC）实现，让 `audio_service` 在 Windows 上真正生效。

- **上游**：https://github.com/HemantKArya/audio_service_win 0.1.0
- **许可**：MIT（见 [LICENSE](LICENSE)）
- **为什么 vendored**：上游满足绝大部分需求，但有两处必须改（见下）。
  fork 后本地修改打 `Pomelo:` 注释，便于将来对比上游。

## 它做什么

`audio_service` 自身的 `platforms` 只有 android / ios / macos / web。
Windows 上 `AudioServicePlatform.instance` 落到 `NoOpAudioService`，
`BaseAudioHandler` 只是空转：媒体键、系统播放控制中心、任务栏媒体卡片
**全部无效**。本包实现 `AudioServicePlatform`，通过
`dartPluginClass` 在 Windows 上自动注册。

## 原生实现要点

| 做法 | 为什么 |
|---|---|
| 自建 message-only 窗口，`GetForWindow` 绑 HWND | 不依赖宿主 runner 的窗口句柄 |
| `MediaPlayer.CommandManager().IsEnabled(false)` | 否则 MediaPlayer 自带的控制逻辑会与手动 SMTC 打架 |
| `UpdateTimelineProperties` 而非全量 `UpdateMetadata` | 后者每秒更新会让封面每秒闪一次 |
| 状态去重（`SetIfChanged` / `mapEquals` / 位置容差 1s） | 位置每秒变，但系统能自己外推，不必每秒跨进程调用 |
| 封面异步加载 + `art_generation_` | 切歌时丢弃上一首迟到加载完的封面 |
| SMTC 不可用时置 `unavailable_` 不重试 | Windows N 版无媒体组件，重试只会刷日志 |

## 本地改动（相对上游）

1. **`configure` 的 appId 兜底为 `kPomeloAumid`**
   上游直接读 `androidNotificationChannelId`，没设时传空串，SMTC 的
   `AppMediaId` 就落空。这里兜底成 `com.pomelo.pomelo`，与 runner 里
   `SetCurrentProcessExplicitAppUserModelID` 保持一致。

2. **新增 `AudioServiceWin.onError` 回调**
   上游只用 `dart:developer log` 打印，不进应用日志。接入后媒体控制失效能
   在「设置 → 运行日志」里看到，用户报「媒体键没反应」时不用猜。

3. **CMake：不用 `apply_standard_settings`**
   Flutter 官方模板给它加 `_HAS_EXCEPTIONS=0`，而本插件的 SMTC 实现大量
   用 `try/catch` 捕获 `winrt::hresult_error`——该宏会让 `try` 编不过。
   改成手工配置等价选项（`/W4 /WX /EHsc`，额外关掉 4100/4244/4267）。

4. **CMake：`cxx_std_20`，不是 17**
   MSVC 14.52（VS 18，GitHub Actions 的 `windows-2025` 就是它）移除了
   `<experimental/coroutine>`，包含即触发 `error C2338: STL1011`。
   C++/WinRT 的 `winrt/base.h` 在 C++17 下会包含那个头，整个插件编不过；
   提到 C++20 后它改用标准 `<coroutine>`。本插件源码不用协程（异步全走
   `IAsyncOperation.Completed` 回调），升级标准不改变运行时行为。
   **这条只在旧版 MSVC（如本机 VS 17）上察觉不到**——本地能编过不代表 CI 能过。

## 配套的宿主改动

见 `windows/runner/main.cpp`：`SetCurrentProcessExplicitAppUserModelID`
必须**在创建任何窗口之前**调用。不设的话进程用 exe 路径生成的隐式身份，
媒体卡片与任务栏/开始菜单会对不上。

## 升级上游时

1. 拉上游新版本，对比 `lib/audio_service_win.dart` 与 `windows/`；
2. 把上述 3 处本地改动重新应用（都带 `Pomelo:` 注释，直接搜即可）；
3. 重点回归：媒体键、控制中心进度拖动、切歌时封面不闪烁、
   Windows N 版不崩。
