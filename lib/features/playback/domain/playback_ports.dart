/// 播放编排层与本地代理之间的最小端口。
///
/// 编排层只依赖这些接口：生产环境由 `MediaProxyAdapter` 包装
/// `MediaProxyServer`、由 `AudioPlayerService` 实现 `PlaybackHost`，
/// 单测可注入假代理与假引擎，不必启动 HTTP 服务或依赖全局单例。
library;

import '../../../shared/models/track.dart';
import 'playback_target.dart';

/// 编排层依赖的本地播放宿主能力。
///
/// 在 [LocalPlaybackEngine] 的基础上补上「已加载判定 / 恢复进度 / seek
/// 抑制 / 队列索引」这些编排层会用到、但目标抽象不需要暴露的能力。
abstract interface class PlaybackHost implements LocalPlaybackEngine {
  /// 当前已实际加载到引擎的曲目 id。
  String? get loadedId;

  /// 引擎里是否已加载了 [id] 这一首。
  bool hasLoaded(String? id);

  /// 是否由用户主动暂停（用于区分用户暂停与播放卡死）。
  bool get userPaused;

  /// 该曲目是否需要从恢复进度续播；不需要时返回 null。
  Duration? resumePositionFor(String id);

  /// 清空恢复进度（已经真正 seek 过之后调用）。
  void clearResumeState();

  /// 记录「上层即将 seek 到 [target]」，在真正 seek 之前抑制假回退。
  void expectSeekTo(Duration target);

  /// 解除回退抑制。
  void clearSeekExpectation();

  /// 等到链路确实已经流出数据再返回（冷启动续播 seek 前调用）。
  Future<bool> waitUntilReady({Duration timeout});

  /// 更新队列位置（通知栏「上一首/下一首」高亮用）。
  void updateQueueIndex(int index);
}

/// 播放编排层与本地代理之间的最小端口。
abstract interface class PlaybackProxy {
  /// 本机回环地址前缀（用于判断地址是否已由代理托管）。
  String get baseUrl;

  /// 生成曲目的本地虚拟播放地址（只构造地址，不等待取链）。
  String registerTrack(
    String cacheKey, {
    required Track item,
    required String quality,
    bool auto = false,
  });

  /// 本地音乐库归档文件的 HTTP 地址；文件不存在/不可用时返回 null。
  String? localFileUrl(String path);

  /// 文件源来源的 `/filesrc` 地址；文件源不可用时返回 null。
  String? fileSourceUrl(
    String cacheKey, {
    required int fileSourceId,
    required String path,
    int startMs = 0,
    int? endMs,
  });

  /// 远端直链登记后的 `/stream` 地址（直连回退路径用）。
  String streamUrl(
    String cacheKey,
    String remoteUrl,
    Map<String, String>? headers,
  );

  /// 预热取链（调用方不得 await）。
  Future<void> prefetchAudio(String cacheKey);

  /// 预热封面。
  Future<void> prefetchCover(String remoteUrl);

  /// 淘汰音频缓存（截断流 / 切换来源时调用）。
  Future<void> evictAudio(String cacheKey);

  // ---------------------------------------------------------------------------
  // 局域网投送（DLNA）
  // ---------------------------------------------------------------------------

  /// 开启局域网监听并返回局域网地址前缀；没有可用局域网地址时返回 null。
  Future<String?> enableLan();

  /// 关闭局域网监听。
  Future<void> disableLan();

  /// 局域网地址前缀；未开启监听时为 null。
  String? get lanBaseUrl;

  /// 是否已开启局域网监听。
  bool get lanListening;

  /// 生成曲目的局域网播放地址；需先 [enableLan]。
  String? lanStreamUrl(
    String cacheKey, {
    Track? item,
    String? quality,
    bool auto = false,
  });

  /// 生成本地音乐库归档文件的局域网地址；需先 [enableLan]。
  String? lanLocalFileUrl(String path);

  /// 生成文件源来源的局域网地址；需先 [enableLan]。
  String? lanFileSourceUrl(String cacheKey, {Track? item});

  /// 生成封面的局域网代理地址；需先 [enableLan]。
  String? lanCoverUrl(String remoteUrl);

  /// 读取曲目缓存的容器时长（毫秒级 Duration）；未知时返回 null。
  Duration? cachedDuration(String cacheKey);
}
