# 踩坑记录

按「问题 → 根因 → 正确做法」记录已经踩过的坑，写代码前先扫一眼，
避免同一个坑踩第二次。

---

## 1. 底部弹层里的输入框被键盘挡住

**现象**：插件导入、音源标识等弹层的输入框，键盘弹起后看不见，或者弹层
底部溢出（`BOTTOM OVERFLOWED BY … PIXELS`）。

**根因**：两个条件缺一不可，缺一个就出问题：

1. `showModalBottomSheet` 的 `isScrollControlled` 默认为 `false`，此时
   sheet 最大高度只有屏幕的 **9/16**。键盘再占掉下半屏，内容必然溢出。
2. 需要把键盘高度转成底部内边距，否则内容会被键盘盖住。

**正确做法**（Flutter 标准写法，别自己发明）：

```dart
showModalBottomSheet(
  isScrollControlled: true,          // 必须
  useSafeArea: true,
  builder: (ctx) => Padding(
    padding: EdgeInsets.only(
      bottom: MediaQuery.viewInsetsOf(ctx).bottom,   // 键盘高度
    ),
    child: ...,
  ),
);
```

**错误示范**：把 `isScrollControlled` 做成调用方传参并默认 false，再在外层
叠 `ConstrainedBox` / 固定高度 / `SingleChildScrollView` 去补救。这些补丁
都是在错误前提上打补丁，越补越乱。

**根本预防：输入框超过 3 个就别用弹层。**

上面那套写法能让 1–3 个输入框在键盘弹起时正常工作，但输入框再多，
即使不溢出，屏幕被键盘占掉一半后可填区域也太窄，体验很差。所以：

- **≤ 3 个输入框** → 用 `showAppModal`，移动端底部弹出；
- **> 3 个输入框** → 改成独立子页面（页面级返回、提交按钮放 AppBar 或底部）；
- **数量动态决定的**（如插件声明的自定义变量，个数由插件决定）→ 一律子页面，
  不能赌它「一般是两三个」。

需要强制居中时给 `showAppModal` 传 `forceCenter: true`（仅用于确实不适合
底部弹出的场景，不替代上面的子页面规则）。

---

## 2. 弹层关闭后立刻 dispose 输入框控制器 → 红屏

**现象**：点「取消」关闭弹层，整个 App 卡在红屏，报
`A TextEditingController was used after being disposed`，随后连带抛出
`_dependents.isEmpty` 断言失败。

**根因**：`showAppModal` 的 Future 在 `Navigator.pop` 时就已经完成，但
关闭动画还在跑（约 200-300ms），这期间 `TextField` 仍会 rebuild，访问到
已经 `dispose()` 的 controller。

**正确做法**：controller 交给页面 `State` 持有，在 `State.dispose()` 里
统一释放；不要在 `await showAppModal(...)` 之后立刻 `dispose()`。

```dart
class _XxxState extends ConsumerState<Xxx> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}
```

**排查提示**：红屏上显示的往往**不是**第一个异常。日志里要往前找
`EXCEPTION CAUGHT BY WIDGETS LIBRARY` 的第一条，那才是真因，后面的
`Another exception was thrown` 都是连带的。

---

## 3. iOS 文件选择器拒绝只带 extensions 的类型组

**现象**：iOS 上「从文件导入插件」直接失败，报
`The provided type group Instance of 'XTypeGroup' should either allow all
files, or have a non-empty "uniformTypeIdentifiers"`。

**根因**：iOS 的文件选择器只认 UTI（Uniform Type Identifier），
`file_selector` 在 iOS 上不会把扩展名自动映射成 UTI。

**正确做法**：三个平台字段都给，各平台各取所需，同时给不冲突：

```dart
const typeGroup = XTypeGroup(
  label: '插件脚本',
  extensions: ['js', 'txt'],                    // 桌面 / Android
  uniformTypeIdentifiers: ['public.plain-text', 'public.source-code'], // iOS
  mimeTypes: ['text/plain', 'application/javascript'],                 // Web
);
```

常用 UTI：`public.plain-text`（txt）、`public.source-code`（js 等源码）、
`public.font`（字体）。

---

## 4. 同一条错误刷屏，把真正的问题淹了

**现象**：日志页几百行全是同一条 `代理封面失败: HandshakeException …`，
既没有 URL 也没有主机名，既没法复现也没法定向。

**根因**：

1. 列表/播放页会对同一张封面反复发请求，失败后没有负缓存，每次失败都记一条；
2. 日志内容只有 `$e`，丢掉了「哪个地址、哪个主机、什么错误类型」。

**正确做法**：

- 失败要有**负缓存**（`Map<cacheId, DateTime>` + TTL），短时间内不重复尝试；
- 日志必须包含定位三要素：**主机名 / 错误类型 / 截断后的 URL**；
- 把异常归类成一句人话（`TLS证书校验失败` / `读取超时` / `连接失败`），
  比原始 `toString()` 有用得多。

```dart
debugPrint(
  '[pomelo] 封面下载异常 host=${_hostOf(url)} '
  'kind=${_describeError(e)} url=${_short(url)}',
);
```

---

## 5. 状态提示常驻 / 加载圈卡死

**现象**：歌已经在放了，界面上还挂着「兜底流程启动」；或者刷新按钮一直
转圈。

**根因**：取链进度来自代理的异步回调。播放成功后，代理仍可能因为并发的
Range 请求迟到上报一条进度；旧曲目的请求也可能在新歌开始后才返回。

**正确做法**：

- 进度上报只接受「当前曲目 + 本次取链未结束」的事件，其余直接丢弃；
- 忙碌态加一个兜底超时自动复位，且这个超时必须**大于**取链超时，否则
  还没取完文案就先消失了。

---

## 6. 把取链放进播放器的 HTTP 请求里现场等

**现象**：没缓存的歌首次播放必失败，切走一会儿再回来又能播。

**根因**：播放器打开网络流有自己的超时。把「查缓存 → 查链接 → 取链 → 兜底」
放在播放器那次请求里同步等待，慢音源（聚合插件要依次试几十个上游）必然
超时；而那次解析其实在后台成功了、链接缓存也写好了，所以切回来立刻能播。

**正确做法**：播放前先调 `MediaProxyServer.prepareStream()` 把链接准备好，
再让播放器去打开那条虚拟地址。同一 cacheKey 的取链要**单飞**（去重），
避免预解析与播放器请求同时打插件。

---

## 7. 日志写得再多，定位不了问题就等于没写

**现象**：日志页几百行，全是 `xxx失败: HandshakeException…` 之类。既没有
URL、没有主机名、没有曲目、没有插件，**用户报问题时给不出能复现的信息，
自己回头查也看不懂**。

**根因**：把日志当成「打印字符串」，而不是「记录可检索的事实」。

**正确做法**（见 `lib/shared/logging/`）：

1. **结构化**：消息 + 键值字段，而不是自然语言拼接。
   ```dart
   AppLogger.instance.warn(
     LogModule.resolve,
     '来源插件取链失败，转入兜底',
     fields: {
       'track': _trackLabel(item),      // 哪首歌
       'plugin': item.pluginId ?? '未知',  // 哪个插件
       'kind': describeError(e),        // 错误归类
     },
     exception: e,
   );
   ```
2. **错误归类**：`describeError()` 把异常压成 `TLS证书校验失败` / `超时` /
   `网络连接失败`，比原始 `toString()` 有用得多。
3. **链路 id（trace）**：一次用户操作分配一个 trace，整条链路都带上。
   日志页点 trace 标签即可只看这一条链路，不用在几百行里翻。
4. **级别**：`debugPrint` 桥接统一降为 debug 级，Release 默认不落盘；
   只有真正的事件才用 info/warn/error。
5. **聚合**：同一键在时间窗内合并成 `×N`，避免一条错误刷屏淹没其它信息。
6. **环境快照**：导出时附带版本、系统、插件列表、代理地址——这些往往比
   日志正文更能说明问题，省去一轮来回追问。

**自检标准**：看到一条 error，能不能只凭它说出「谁、在哪一步、和什么有关、
大概是什么方向」。说不出来就是日志不合格。

---

## 8. WebDAV 覆盖式 MOVE 在坚果云上返回 409

**现象**：WebDAV 备份**第一次成功，之后每次都失败**，报「父目录不存在（409）」，
且远端目录里残留一个 `pomelo-backup-latest.json.tmp`。

**根因**：备份的写入流程是「PUT 到 `.tmp` → MOVE 覆盖正式名」，为了断网时
不截断唯一一份备份。问题出在最后那步 MOVE：

- MKCOL 建目录早就成功了（已存在返回 405，代码里容忍了）；
- PUT `.tmp` 也成功了（所以残留文件在）；
- **MOVE 覆盖一个已存在的目标时，坚果云无视 `Overwrite: T`，直接返回 409。**

409 被一路抛给用户，而文案又把它写死成「父目录不存在」，于是所有排查都
被引向建目录逻辑——实际跟目录一点关系没有。第一次备份时目标文件还不存在，
MOVE 直接成功，所以「第一次总是好的」。

**正确做法**：MOVE 遇到 409 时，先 DELETE 目标再重试一次；`overwrite: false`
时不要删（那是「目标存在就失败」的正常语义）。

```dart
try {
  await _send('MOVE', from, headers: {'Destination': ..., 'Overwrite': 'T'});
} on WebDavException catch (e) {
  if (e.statusCode != 409 || !overwrite) rethrow;
  await _deleteQuietly(to);   // 坚果云不认 Overwrite，只能自己清目标
  await _send('MOVE', from, headers: {'Destination': ..., 'Overwrite': 'T'});
}
```

**教训**：

1. **409 不能一律翻译成「父目录不存在」**。同一个状态码在 MKCOL/PUT 是缺父
   目录，在 MOVE/COPY 是目标冲突。文案写死会把排查带偏。
2. **测试替身不能开特判**。之前的 fake 服务器在 MKCOL 里对 `pomelo` 写了
   `|| parent == 'pomelo'` 的后门，正好掩盖了「baseUrl 子目录不存在」缺陷；
   后来又没实现 MOVE，于是这个缺陷也测不出来。替身要按**真实服务器的怪癖**
   写，不是按理想规范写。
3. **有临时文件残留时，先看它属于哪一步**。`.tmp` 还在 = PUT 成功、MOVE 失败，
   直接排除掉建目录和上传，范围立刻缩到一半。

---


## 9. 快照与业务文件放同一目录，会被业务逻辑一起删掉

**现象**：备份恢复失败时提示「已回滚」，但用户的自定义字体还是没了。

**根因**：字体恢复的做法是「清空 `fonts/` 再写入新字体」，而恢复前的快照
是 `<原文件>.pre-restore`，**就放在 `fonts/` 里**。清空目录把快照本身也删了，
回滚时找不到快照，只能跳过，但 UI 仍报告失败项「已回滚」。

**正确做法**：快照必须和业务目录隔离，放在独立的 `backup_restore_tmp/` 下，
按 section 命名；恢复时先写临时文件再 rename，最后才清理旧文件。

**推广**：任何「先清空再写入」的恢复逻辑，都要检查清空范围里有没有宝贵数据
（快照、备份、锁文件）。

---

## 10. 「读-改-写」只给写加锁，等于没加锁

**现象**：同时收藏好几首歌，最后只剩一首；播放历史偶尔少几条。

**根因**：`JsonFileStore` 只把**写**排进队列，**读**不进队列。两个并发
`toggleFavorite` 各自读到同一份旧列表，后写的那次覆盖先写的。

**正确做法**：整个「读 → 改 → 写」过程都要落在同一个临界区里（见
`LibraryStore._serialized`），只串行化写是不够的。

**自检**：看到 `await read()` 后跟着 `state = ...; await write(...)`，就要问
「两个调用同时进来会怎样」。

---

## 11. 异步结果位的「代数」必须先写入，再启动异步函数

**现象**：插件同步抛错（比如「请先登录」）被显示成「调用超时」，要白等 45 秒。

**根因**：worker 里 `globalThis.__invokeGen = $gen` 写在 IIFE **之后**。IIFE
内「同步抛错」和「方法未实现」两条分支在 `await` 之前就检查代数，此时还是旧值，
结果永远写不进去，轮询只能空转到超时。

**正确做法**：代数赋值与结果清理必须放在 IIFE 之前、同一次 `evaluate` 里。

---

## 12. 备份包里有什么，要看数据模型的 `toJson`，不能只看文件名

**现象**：备份到的 WebDAV 里带着插件的登录凭证，而 UI 写着「不含密码」。

**根因**：`plugins` 段直接读 `plugins.json`，而 `PluginRecord.toJson()` 含
`auth`（`setAuth` 写入的 credentials）。`_stripSecrets` 当时只处理了 settings。

**正确做法**：新增一个备份 section 时，追到它序列化的数据结构里逐字段确认，
把凭据类字段显式剔除；同时在 UI 文案里写清楚备份包含/不包含什么。

---

## 13. 同一份数据不能「运行时读 A、备份读 B」

**现象**：WebDAV 备份里「插件」一直是空的，勾选「备份包含插件登录凭证」也没用；
换端恢复后插件全都没登录。更糟的是升级到 v0.6.0 后，**本地插件列表直接消失**。

**根因**：两处断点叠在一起。

1. `c376354` 把备份的收藏/历史/插件/播放快照改成从 SQLite 导出，但只有收藏与
   历史真的迁进了库。插件运行时的 `PluginRepository` 读写仍是
   `plugins/plugins.json`，播放快照仍是 `playback_state.json`。库里的
   `plugins` / `snapshots` 两张表**只有迁移器写过一次**，之后无人同步。
   于是备份读到的是迁移那一刻的快照（或空表），恢复写进库表后运行时也看不见。
2. `JsonToSqliteMigrator` 迁移完把 `plugins.json` / `playback_state.json`
   改名成 `*.migrated-v1`，而插件仓库只认正式文件名 → 升级后读到空。

**正确做法**：

- 一份数据只有**一个**权威存储。插件记录、播放快照、媒体库、收藏、播放记录现在都落在
  `library.sqlite`（`plugins` / `snapshots` / `playback_queue` / `playback_cursors` /
  `tracks` / `favorites` / `play_history` 等表），备份与运行时共用。
- 改存储位置时，先 grep 这个数据的**所有**读写点，确认不会出现「一半读文件、
  一半读库」。只改备份不改运行时，症状是静默的——导出不报错，只是内容为空。
- 2026-12-15 起不再兼容旧版 JSON 数据格式：`JsonToSqliteMigrator` 与
  `LegacyJsonRescue` 已删除，不再读取 `favorites.json` / `history.json` /
  `plugins.json` / `playback_state.json`。库内升级只丢弃不符合新结构的旧数据
  （v4→v5 的旧 history 行、旧统计桶、无法按新格式解析的队列行），符合的保留。

**回归测试**：`test/backup/plugin_credentials_roundtrip_test.dart`、
`test/backup/restore_semantics_test.dart`。

---

## 14. Windows 热重启直接退出，是 media_kit 的唤醒回调悬空

**现象**：调试时点热重启（或 IDE 的重启按钮），控制台先打印

```
media_kit: NativeReferenceHolder: Located ...
media_kit: NativeReferenceHolder: Found 1 reference(s).
media_kit: NativeReferenceHolder: Disposing:
...
Lost connection to device.
```

然后进程直接消失，没有任何 Dart 异常。Windows 事件日志里是 `0xc0000005`、
Exception data `8`（执行访问冲突）、模块 `unknown`。

**根因**：media_kit 在 debug 下把 mpv 句柄记到
`%TEMP%\com.alexmercerind.media_kit.NativeReferenceHolder.<pid>`，热重启后
`MediaKit.ensureInitialized()` 会对这些旧句柄发 `quit`。但句柄上的唤醒回调是
`NativeCallable.listener`，绑定在旧 Isolate 上；热重启不执行 `dispose()`，
回调内存已经回收，mpv 一回调就跳到已释放的地址，进程崩溃。

**正确做法**：在 `MediaKit.ensureInitialized()` 之前先调
`clearStaleMediaKitHandles()`
（`lib/features/playback/data/media_kit_hot_restart_guard.dart`），
对残留句柄先 `mpv_set_wakeup_callback(ctx, nullptr, nullptr)` 再 `quit`。
这段实现依赖 media_kit 的内部约定（临时文件名、512 大小缓冲），
**升级 media_kit 后要复核**；上游修掉后可直接删除。

## 15. 用 mpv 的 error 日志推断「播放失败」，会把正常播放判死

**症状**：单曲循环第二遍播 1–3 秒就弹「播放失败」并停掉引擎；手动点播
同一首（读同一份缓存）却完全正常。只在 iOS 上复现。

**当时的实现**：订阅 `player.stream.error`，收到 error 后挂 3 秒定时器，
到点比较播放位置有没有推进——没推进就判定卡死，停引擎 + 跳下一首。

**为什么错**：mpv 的 error 流分不清致命与可恢复。首次 open 的
`Failed to open`、网络分片重试、**上一遍播完的 EOF 残留**，全都按 error
级别输出。上一遍结尾的错误常常在新一遍已经开始（代次已自增）之后才送达，
而探测记下的基准位置还是上一遍结尾的十几秒；新一遍从 0 开始，
`nowPos > 基准` 永远不成立，于是正常播放被判成卡死。

日志时间戳能直接对出来：重播 `14:37:49.029`，失败日志 `14:37:52.034`
（= 3 秒定时器到点），错误实际到达 `14:37:49.034`——比代次自增晚 5 毫秒。

**正确做法**：只处理**确定失败**——`open()` 抛异常、取链彻底失败。
这些是代码里明确知道失败了，不需要靠观察位置去猜。mpv 的 error 流
不参与播放成败判定。

**为什么不再加回「更聪明的判据」**：代次守卫、双样本采样都试过，
都只是把误判概率降低，没有消除「用间接证据推断失败」这个根本问题。
真卡死时用户手动切歌即可；误伤正常播放才是更贵的错误。

## 16. 往播放流程里塞等待与确认，会把失败伪装成成功

**症状**：App 长时间在后台，回到前台点播放，界面一直转圈。日志里有
「已开始播放」，但代理那边**一条音频请求都没有**；切歌、上一首、下一首
全都一样，只有重启 App 才恢复。三次连续播放的「开始播放 → 已开始播放」
时间差全是 2.6 秒。

**当时的实现**：点播放的流程被插了两步：

```dart
await proxy.prefetchAudio(cacheKey);   // ① 等取链完成
await _openAndVerify(item, url);       // ② 打开后等 2.5 秒确认时长
```

`_openAndVerify` 的超时分支是 `if (player.playing) return;`——等不到时长
就认为「已经在播了」，算成功。

**为什么错**：

- ① 让播放流程去等取链。取链是代理那一层的事，慢音源（聚合插件要依次
  试几十个上游）能把它拖到几十秒，而界面早已切成新歌。
- ② 的判据根本不成立：`player.playing` 是 media_kit 在**下发播放指令**
  的瞬间就置 true 的，与 mpv 有没有真的拉到数据无关。于是「没去拉流」
  被判成「播放成功」——日志打出「已开始播放」、loading 复位，然后永远
  等下去。**失败被伪装成成功，比直接失败更糟**：不会重试、不给提示。

判断依据的强度要分清：`open()` 返回 < `playing == true` < **位置推进**。
只有最后一个是「音频数据真的被读到并解码出来了」——它可用于 UI 阶段与
播放统计，但**不再用于取链失败计数**。

**正确做法**：播放流程只有三步——

```
构造本地代理地址 → 交给 mpv → 结束
```

取链在代理的 HTTP 请求内完成，播放层不等待、不确认。代理可用时
`prefetchAudio` 只做 `unawaited` 的预热（提前告诉代理「这首可能要播」），
绝不允许 `await`。

取链成败完全在代理层判定：代理拿到播放链接并把数据流返回给播放器
（写入 `.part` 成功或透传首字节已返回）即算取链成功，不等「真的出声」；
取链失败计数也只在代理层。播放器只管播放，不再提供
`notePlaybackFailed` / `notePlaybackSucceeded` 这类 API。这条由
`test/architecture/layer_rules_test.dart` 守着：播放层与代理对外 API
均不得出现取链成败计数方法，代理源码必须保留自身的取链成功标记。

**推广**：任何「打开一个外部资源，再问一句你好了吗」的模式都要先问——
这个「好了吗」的信号，是真的来自资源内部，还是来自我们自己刚发出去的
那条指令？后者永远会说「好了」。

---
