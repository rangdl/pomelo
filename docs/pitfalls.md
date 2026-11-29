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
