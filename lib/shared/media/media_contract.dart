/// 媒体地址与缓存配额的共享约定。
///
/// 这一层只放「宿主各处都要用、且与具体 feature 无关」的小工具：
/// 地址判定、缓存占用描述，以及一对可注入的钩子。
///
/// 钩子存在的意义是**依赖方向**：`shared/` 是底座，不能反过来 import
/// `features/playback/`。具体实现在启动时（`main.dart`）注入，
/// 未注入时（单测、单实例启动失败）调用方自动降级为不使用本地代理。
library;

/// 是否为可直接下载的远端 http(s) 地址。
///
/// 插件有时把封面写成 `data:image/svg+xml;base64,…`（占位图）或本地路径，
/// 这类地址既不能交给代理下载，也不能交给 `Image.network`，需调用方单独处理。
bool isRemoteHttpUrl(String url) =>
    url.startsWith('http://') || url.startsWith('https://');

/// 媒体缓存占用（字节）。
class MediaCacheUsage {
  const MediaCacheUsage({required this.audioBytes, required this.coverBytes});

  static const empty = MediaCacheUsage(audioBytes: 0, coverBytes: 0);

  final int audioBytes;
  final int coverBytes;

  int get total => audioBytes + coverBytes;
}

/// 把远端封面地址换成「本地代理地址」的函数。
///
/// 由播放模块在启动时注入；返回 null 表示当前没有可用的本地代理
/// （例如单测环境），调用方应保留原始地址。
typedef ArtworkUrlRewriter = String? Function(String url);

/// 远端封面地址 → 本地代理地址 的注入点。
///
/// 默认空实现：直接返回 null，调用方原样使用远端地址。
ArtworkUrlRewriter? artworkUrlRewriter;

/// 把远端封面地址换成「本地代理地址」。
///
/// 本地服务会下载并落盘缓存，避免每次列表滚动都重新请求远端；
/// 非 http(s) 地址与未注入代理时（如单测）原样返回。
String cachedArtworkUrl(String url) {
  if (!isRemoteHttpUrl(url)) return url;
  return artworkUrlRewriter?.call(url) ?? url;
}

/// 需要立刻生效的「运行时配置」注入点。
///
/// 缓存上限与证书策略都由 `shared/settings/` 持有状态，但真正执行策略的
/// 媒体代理在播放模块里。这里把「应用配置」抽成一个回调，设置项变更时调用，
/// 底座就不必知道代理类的存在。
class MediaRuntimeHooks {
  const MediaRuntimeHooks({
    required this.applyCacheLimit,
    required this.applyTlsPolicy,
    required this.readUsage,
    required this.clearAudioCache,
    required this.clearCoverCache,
    required this.clearLinkCache,
  });

  /// 设置新的缓存上限（字节，0 表示不限制），并立即执行一次清理。
  final void Function(int bytes) applyCacheLimit;

  /// 设置新证书策略，对代理后续新建的 HttpClient 生效。
  final void Function({required bool allowInvalidCertificate}) applyTlsPolicy;

  /// 当前缓存占用；媒体服务未启动时返回 [MediaCacheUsage.empty]。
  final Future<MediaCacheUsage> Function() readUsage;

  /// 清空音频缓存。
  final Future<void> Function() clearAudioCache;

  /// 清空封面缓存。
  final Future<void> Function() clearCoverCache;

  /// 清空播放链接缓存。
  final Future<void> Function() clearLinkCache;
}

/// 当前生效的运行时钩子；未注入时相关设置为空操作。
MediaRuntimeHooks? mediaRuntimeHooks;
