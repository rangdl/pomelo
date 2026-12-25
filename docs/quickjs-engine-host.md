# QuickJS FFI 引擎宿主（原生大栈线程）

> 状态：已实现（阶段 1–3）。阶段 4「退场旧补丁」待 Windows 真机验证后再做。
> 关联代码：`packages/quickjs_engine/native/cxx/pomelo_engine_host.cpp`、
> `packages/quickjs_engine/lib/quickjs/pomelo_engine.dart`、
> `lib/features/plugins/runtime/engine/bridge_isolate.dart`。

## 1. 为什么迁

插件 JS 原先直接跑在 Dart worker isolate 线程上，QuickJS 与 Dart/FFI 共用同一根
线程栈。Windows 上 `Isolate.spawn` 出来的 worker OS 栈 reserve 只有 1MB，深递归
（Babel regenerator 产物单帧可达上万字节）会打穿进程栈，表现为原生
`EXCEPTION_GUARD_PAGE` 闪退，且崩溃点会漂移到任意正在执行的代码。

新宿主把 QuickJS 搬到 **C++ 自建的大栈线程**（默认 16MB），JS 不再与 Dart 共享栈，
超时也从「杀 isolate」改为 `JS_SetInterruptHandler` 打断。

## 2. 总体结构

```
┌──────────── Dart 主 isolate（UI）────────────┐
│ PomeloPluginRuntime → PluginHost (SendPort)   │
└───────┬───────────────────────────┬───────────┘
        │ SendPort                  │ SendPort
┌───────▼────────────┐   ┌──────────▼─────────────────┐
│ 调用方 isolate      │   │ 回调服务 isolate（单例）      │
│ pluginWorkerMain   │   │ BridgeIsolate               │
│  NativeJsRuntime   │   │  ├ Native Port ← native     │
│   (阻塞 FFI invoke) │   │  ├ BridgeRouter: xhr /      │
└───────┬────────────┘   │  │ crypto / zlib / storage   │
        │ FFI            │  └ pomelo_complete_call      │
┌───────▼────────────────┴────────────────────────────┐
│ C++ 引擎宿主（libquickjs_c_bridge_plugin）            │
│  引擎注册表 engineId → Engine                        │
│  Engine = 原生线程(16MB 栈) + JSRuntime/JSContext     │
│           + 任务队列 + 条件变量 + 待回复 call 槽位      │
│  JS 全局：call / callAsync / push / setTimeout        │
└─────────────────────────────────────────────────────┘
```

- **每个插件一个引擎实例**，保留插件间隔离。
- **调用方 isolate**：仍是一插件一个 worker，只做 SendPort 转发与阻塞 FFI invoke，
  不执行 JS；`PomeloPluginRuntime` 门面与 `plugin_providers.dart` 生命周期基本不变。
- **回调服务 isolate**：单例，接收 Native Port 消息，执行 Dart 侧宿主能力，再用
  `pomelo_complete_call` 回复。**绝不调用阻塞 invoke**。

## 3. 协议

### Dart → 引擎（阻塞 FFI）

```c
int32_t pomelo_invoke(int32_t engine_id, const char* code,
                      const char* args_json, int32_t timeout_ms,
                      char** out_json);
```

- `code` 在引擎线程上 `JS_Eval`（全局脚本），`args_json` 解析后挂在
  `__pomelo_args`；若结果是 Promise，则驱动 pending jobs / 定时器 / 异步回调直到
  settle 或超时。
- 返回统一信封：`{"ok":true,"value":...}` 或
  `{"ok":false,"error":{"message","code","stack"}}`。
- 超时由 `JS_SetInterruptHandler` 触发 `JS_ThrowInterrupted`（不可捕获），错误码
  映射为 `TIMEOUT`；`pomelo_interrupt(engineId)` 可提前打断。

### 引擎 → Dart（JS 全局）

```js
call({target, op, args})      // 同步阻塞，返回 {ok, data|error}
callAsync({target, op, args}) // 异步，返回 Promise<{ok, data|error}>
push(type, payload)           // 单向通知（日志 / 未处理 Promise 拒绝）
```

| target | op | 同步性 | 实现 |
|---|---|---|---|
| `crypto` | `md5` `sha1` `aesEncrypt` `aesDecrypt` `rsaEncrypt` `randomBytes` `heDecode` | `call` | `LxCrypto` / `package:html` |
| `zlib` | `inflate` `deflate` | `call` | `dart:io` gzip/zlib |
| `storage` | `get` `set` `remove` `keys` `clear` | `call` | `PluginStorage` |
| `xhr` | `send` | `callAsync` | `executeXhrRequest`（`extensions/xhr.dart`） |
| `xhr` | `abort` | `call` | 标记 aborted 集合 |
| 日志 | — | `push('log', {tag, message, level})` | worker `_log` → 主 isolate `onLog` |

### 跨线程回调

- 原生 → Dart：`Dart_InitializeApiDL` + `Dart_PostCObject` 向回调服务 isolate 的
  Native Port 投递 JSON 字符串。
- 引擎线程在同步 `call` 上阻塞在条件变量上（20ms 分片检查 deadline/取消），
  Dart 通过 `pomelo_complete_call(engineId, callId, responseJson)` 写槽位并通知。
- `callAsync` 不阻塞：完成事件排队，引擎线程在 pending jobs / 定时器 / 主循环中
  调用 Promise resolver/rejecter。
- `push` 直接投递到 worker isolate 的 Native Port；worker 在回复调用结果前先排空
  推送队列，保证日志顺序。

## 4. 死锁规避规则

- **R1（角色分离）**：调用方 isolate 只调阻塞 `pomelo_invoke`；回调服务 isolate
  只收 Native Port 并回 `pomelo_complete_call`，不得调用 `PomeloEngine.invoke` /
  `create`。由 `test/architecture/layer_rules_test.dart` 守卫。
- **R2（回调内不得回呼同一引擎）**：回调处理时引擎线程正在等本次回复；需要后续
  动作只能放进本次响应（由 JS 继续执行）或用 `callAsync`。
- **R3（回调服务永不做阻塞调用）**：保证其事件循环能持续响应所有引擎回调。
- **R4（必回且只回一次）**：Dart handler 必须在 deadline 内恰好回复一次，异常也
  转成 `{ok:false,error}`；超时后 native 丢弃迟到回复。
- **R5（锁顺序）**：引擎线程等待回复时不持有任务队列锁；`complete_call` 只操作
  槽位锁并 notify。
- **R6（销毁顺序）**：dispose 从调用方 isolate 发起；有在途 invoke 时先
  `pomelo_interrupt` → invoke 返回 → `pomelo_engine_destroy`（join 线程）。
- **R7（UI 隔离）**：UI isolate 永不调用阻塞 invoke，只经 SendPort 通信。
- **R8（顺序性）**：同一引擎的回调消息投递到同一个回调服务 isolate。

## 5. 平台线程栈

| 平台 | 方式 |
|---|---|
| Windows | `CreateThread(..., STACK_SIZE_PARAM_IS_A_RESERVATION)`，默认 16MB，失败回退 8MB，再失败则创建失败 |
| Android / Linux / iOS / macOS | `pthread_attr_setstacksize(16MB)` + 64KB guard，失败回退 8MB / 4MB；全部失败则创建失败（不再退回默认小栈） |

引擎线程内创建 `JSRuntime`，`JS_SetMaxStackSize(rt, stackSize - 1MB)` 留出抛错余量。

## 6. 分阶段状态

| 阶段 | 内容 | 状态 |
|---|---|---|
| 1 | C++ 引擎宿主 + 统一 invoke + interrupt + Native Ports | 已完成 |
| 2 | Dart 桥接层（NativeJsRuntime / BridgeIsolate / BridgeRouter） | 已完成 |
| 3 | 三个 compat 层改走 call/callAsync/push，XHR 去轮询 | 已完成 |
| 4 | 退场 `/STACK:8388608`、`quickjs.c` Windows 钳制、`_autoStackBudget`、旧同步桥 | 部分完成：`/STACK` 与 `_autoStackBudget`/`getCurrentThreadStackLimits` 已删；`quickjs.c` Windows 钳制保留给旧 `QuickJsRuntime2`（新引擎不依赖）；旧同步桥待 Windows 真机验证后删除 |
