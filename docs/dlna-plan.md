# DLNA 投送方案

> 状态：已实现（协议栈与单测完成；**未做真机/真实渲染器验证**）。
> 目标：完整实现 DLNA（UPnP AV）协议，支持发现局域网 MediaRenderer、
> 投送代理地址播放、暂停/继续/停止/Seek/音量控制、状态与位置同步。
> 不额外实现“上一首/下一首”协议动作（AVTransport 标准无此动作，曲目切换由应用层
> 通过新的 `SetAVTransportURI` 完成）。

## 一、协议范围

| 层 | 模块 | 内容 |
|---|---|---|
| 发现 | `ssdp_client.dart` | UDP 组播 `239.255.255.250:1900`，`M-SEARCH`（`ST: urn:schemas-upnp-org:device:MediaRenderer:1`），监听 `NOTIFY` 与响应；解析 `LOCATION`、`USN`、`ST`、`MX`；设备过期与重新发现 |
| 描述 | `device_description.dart` | HTTP GET 设备描述 XML，解析 `friendlyName`、`UDN`、`deviceType`、`serviceList`，取 AVTransport / RenderingControl 的 `controlURL` / `eventSubURL` / `SCPDURL`；解析 SCPD |
| 控制 | `av_transport_client.dart` | SOAP 1.1 调用 `SetAVTransportURI`、`Play`、`Pause`、`Stop`、`Seek`、`Next`、`Previous`、`GetTransportInfo`、`GetPositionInfo`、`GetMediaInfo`、`GetDeviceCapabilities`、`GetTransportSettings`、`SetPlayMode` |
| 控制 | `rendering_control_client.dart` | `GetVolume`、`SetVolume`、`GetMute`、`SetMute` |
| 事件 | `gena_client.dart` | `SUBSCRIBE` / `UNSUBSCRIBE`、`CALLBACK`、`TIMEOUT` 续订，解析 `LastChange` XML；无 GENA 时退化为轮询 `GetPositionInfo` |
| 模型 | `dlna_device.dart`、`didl_lite.dart` | DIDL-Lite 元数据生成与解析（`dc:title`、`upnp:artist`、`upnp:album`、`res` 等） |
| 错误 | `dlna_error.dart` | UPnP 错误码映射（701/702/714/716 等）、超时、设备离线、HTTP 失败 |
| 网络 | `dlna_network.dart` | 多网卡枚举、选择与渲染器同网段地址、`SOAPACTION` 头、XML 转义 |

## 二、代理层改造

| 缺口 | 改造 |
|---|---|
| 只监听 loopback | 增加 LAN 监听模式：投送时绑定 `InternetAddress.anyIPv4`（或按网卡绑定），生成局域网 URL；保留 secret 鉴权 |
| URL 生成 | `lanStreamUrl(cacheKey)`：本机局域网 IP + 同一 secret + token |
| 响应头 | `Content-Type`、`Content-Length`、`Accept-Ranges: bytes`、`Content-Range`；可选 `DLNA.ORG_*` 头 |
| 容器时长 | 缓存任务解析容器头得到时长，写入缓存索引；播放器与 DLNA 统一获取 |
| 生命周期 | 投送期间保持 LAN 监听；停止投送后关闭 |

## 三、播放目标整合

```
选择投送设备 → DlnaDiscoveryController 列出 MediaRenderer
  → 选择目标 → playbackTargetProvider 切到 DlnaRendererTarget
  → 编排层 target.open(PlaybackMedia(proxyLanUrl, meta))
      → SetAVTransportURI + DIDL-Lite → Play
  → 状态/位置来自 GENA 事件（或轮询）→ 驱动 UI 与自动切歌
  → 停止投送 → target.stop() → 切回 LocalEngineTarget
```

取链、缓存、边下边存仍由代理负责，DLNA 渲染器请求代理的 LAN URL；取链成功计数同样适用于 DLNA 场景。

## 四、平台权限

- **Android**：`INTERNET` 已有；需 `ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_MULTICAST_STATE`（多播锁）；Android 13+ 视实现需 `NEARBY_WIFI_DEVICES` 或 `ACCESS_FINE_LOCATION`。
- **iOS**：`Info.plist` 需 `NSLocalNetworkUsageDescription`。
- **Windows**：无额外权限，防火墙首次可能弹窗。
- 依赖：`xml` 已在 `pubspec.yaml`；UDP 组播用 `dart:io` `RawDatagramSocket`。

## 五、测试

- 协议单测用本地假 UPnP 设备与 XML 夹具：SSDP 响应解析、设备描述解析、SOAP 请求/响应、GENA 通知解析、DIDL-Lite 生成。
- 代理 LAN URL 与响应头测试。
- 真机兼容矩阵：不同品牌渲染器对 `SetAVTransportURI` 的 DIDL-Lite、Seek 模式（REL_TIME/TRACK_NR）、Range 支持差异；不支持 GENA 时轮询降级。

## 六、风险

1. 不同品牌渲染器兼容性差异大，需要降级路径。
2. iOS 本地网络权限未授权时 SSDP 无响应，需提示用户开启。
3. 投送期间本地引擎与远端目标可能同时存在，`PlaybackOrchestrator` 必须保证同一时间只有一个活动目标。

## 七、实施记录

### 实际落地结构

```
lib/features/dlna/
  domain/        dlna_device.dart / didl_lite.dart / dlna_error.dart
  data/          ssdp_client.dart / device_description.dart / av_transport_client.dart
                 rendering_control_client.dart / gena_client.dart / dlna_network.dart
  application/   dlna_discovery_controller.dart / dlna_renderer_target.dart
                 dlna_cast_controller.dart
  presentation/  dlna_screen.dart / dlna_device_sheet.dart
```

### 与编排层/统一输出的整合

- `DlnaRendererTarget` 实现 `PlaybackTarget` 与 `RemoteVolumeControl`：
  `open()` 发送 `SetAVTransportURI`（DIDL-Lite 元数据）+ `Play`；状态同步优先 GENA
  `LastChange` 订阅，失败或设备不支持时降级为轮询 `GetTransportInfo` / `GetPositionInfo`；
  从播放中转为 `STOPPED` 时发出 `PlaybackCompleted`（用户主动 `stop()` 不发出）；
  位置首次从 0 推进到非零时发出一次 `advancedStream`（仅用于 UI/统计）。
- `PlaybackOrchestrator` 负责远端目标生命周期与唯一活动目标约束：
  `castToRemote(targetKey, item: ...)` 先停本地、开启代理 LAN 监听、经注入的
  `RemoteMediaPlanner` 构造 `PlaybackMedia`（局域网 URL）、经注入的 `RemoteTargetFactory`
  构造目标并 `open()`；订阅 `completedStream` 接自动切歌、`advancedStream` 接播放统计；
  失败路径统一关闭 LAN 监听。`stopRemoteCast()` 停止远端并关闭 LAN 监听。
- `features/playback` 不直接 import `features/dlna`，两者通过 `main.dart` 中覆盖
  `remoteTargetFactoryProvider` / `remoteMediaPlannerProvider` / `remoteCastPickerProvider`
  装配，避免循环依赖。
- UI 统一读取 `playbackOutputProvider`（`ActivePlaybackOutput`）：投送时状态与控制自动
  切到远端目标（音量/静音经 `RemoteVolumeControl`，不支持静音时退化为设置音量）；
  「更多」面板提供「投送到设备 / 停止投送」入口，播放页显示「正在投送到 …」。
- `DlnaCastController` 生产环境默认经编排器投送（`useOrchestrator: true`），只负责
  LAN 监听生命周期与投送状态同步；单测可关闭编排器直接验证协议行为。

### 代理层与平台权限

- 代理增加 LAN 监听（`enableLan()` / `disableLan()` / `lanBaseUrl` / `lanListening`），
  投送期间开启、停止或失败时关闭；仍保留 secret 鉴权。
- 统一响应头（`Content-Type` / `Content-Length` / `Accept-Ranges` / `Content-Range`）
  与容器时长探测（`media_duration_probe.dart`），播放器与 DLNA 共用。
- Android `AndroidManifest.xml` 增加 `ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、
  `CHANGE_WIFI_MULTICAST_STATE`；iOS `Info.plist` 增加 `NSLocalNetworkUsageDescription`。

### 测试

- `test/dlna/` 9 个测试文件共 102 项：SSDP 发现与解析、设备描述与 SCPD、SOAP 客户端
  （AVTransport / RenderingControl）、GENA 订阅与 `LastChange` 解析、DIDL-Lite、
  网络工具、`DlnaRendererTarget`、`DlnaDiscoveryController`、`DlnaCastController`
  （直连与编排模式）。
- `test/proxy/dlna_proxy_test.dart` 3 项：代理 LAN 地址、投送 URL 与响应头。
- 架构守卫 `test/architecture/layer_rules_test.dart` 已将 `dlna` 纳入分层依赖检查。

### 未验证项

- 未在真实 Android / iOS / Windows 设备与真实 DLNA 渲染器（电视/音箱）上验证投送、
  GENA 兼容性、多网卡选路与防火墙行为；真机兼容矩阵仍需后续补测。


## 八、发现不到设备的排查与修复（2026-12-25）

用户反馈「DLNA 搜不到设备」，逐项核对后发现四个叠在一起的原因：

| 原因 | 位置 | 修复 |
|---|---|---|
| 只搜 `ST: urn:schemas-upnp-org:device:MediaRenderer:1`，很多电视/音箱只响应 `ssdp:all`（且回 `upnp:rootdevice` 或 uuid） | `dlna_discovery_controller.dart` | 改为 `ssdp:all` 搜索，拉设备描述后再按 `deviceType` + `AVTransport` 筛选；NOTIFY 也不再按 ST 预过滤 |
| Android 只声明了 `CHANGE_WIFI_MULTICAST_STATE`，运行期从未持有 `WifiManager.MulticastLock`，Wi-Fi 省电会过滤组播 | `MainActivity.kt`、`shared/platform/multicast_lock.dart` | 新增 `pomelo/network` 通道，发现/监听期间按引用计数持有组播锁 |
| `joinMulticast` 未指定网卡；且多网卡排序可能把蜂窝网卡（rmnet/ccmni，10.x）排在 Wi-Fi 前 | `ssdp_client.dart`、`dlna_network.dart` | 加入组播时指定首选 LAN 网卡；接口排序把 wlan/eth 置于蜂窝网卡之前 |
| 扫描完成时用本次结果覆盖 `state.devices`，把扫描期间 NOTIFY 刚发现的设备冲掉；指定网卡绑定失败时直接报错 | `dlna_discovery_controller.dart`、`ssdp_client.dart` | 合并扫描期间 NOTIFY 设备；绑定失败回退通配地址 |

未验证项：仍需在真实 Android 手机 + 局域网电视/音箱上确认发现与投送（本机无真机）。

### 真机验证清单补充（2026-12-25 复审）

- 验证 Wi-Fi 已连上但**无外网**（如仅局域网路由）的场景：部分 Android ROM 会把 M-SEARCH 的 `sendto` 静默失败或丢弃组播，需要确认能收到设备响应；若仍搜不到，抓包/日志确认 `sendto` 是否报错或流量是否真的发到了 Wi-Fi 网卡。
- 确认息屏/切后台再回来时 `MulticastLock` 仍生效（Activity 重建不丢锁），NOTIFY 的 alive/byebye 能持续更新设备在线状态。
