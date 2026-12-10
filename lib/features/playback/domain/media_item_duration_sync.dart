/// 系统媒体控制（SMTC / 通知栏 / 锁屏）时间轴的时长同步判定。
///
/// 抽成纯逻辑便于单测——`AudioPlayerService` 依赖 media_kit 原生库，
/// 在单测里实例化不起来。
///
/// 为什么需要它：系统媒体卡片的时间轴端点只认 `MediaItem.duration`，
/// 不看播放器内部的 `effectiveDuration`。网络音源插件给出的 `Track.duration`
/// 经常为空，`MediaItem.duration` 因此是 null，系统收到的 `EndTime` 为 0——
/// 表现为**进度条可见但拖不动**（可拖范围是 [0, 0]）。mpv 解析出真实时长后
/// 必须把它补回 `MediaItem`。
class MediaItemDurationSync {
  const MediaItemDurationSync._();

  /// 判断是否需要把引擎时长补回媒体项。
  ///
  /// 四个条件缺一不可：
  /// - [engineDuration] 为正：0 表示 mpv 还没解析出来，写了反而把时间轴钉死在 0；
  /// - [currentDuration] 与它不同：部分流会反复发射同一时长，无变化时重发
  ///   会让系统每帧重建媒体卡片（封面闪烁）；
  /// - [loadedId] 非空：换曲瞬间引擎里还残留上一首的媒体；
  /// - [loadedId] 与 [mediaItemId] 相同：否则会把**上一首**的时长钉到新曲目上，
  ///   时间轴端点与进度条比例全错。
  static bool shouldApply({
    required Duration engineDuration,
    required Duration? currentDuration,
    required String? loadedId,
    required String? mediaItemId,
  }) {
    if (engineDuration <= Duration.zero) return false;
    if (loadedId == null || loadedId.isEmpty) return false;
    if (mediaItemId == null || loadedId != mediaItemId) return false;
    return engineDuration != currentDuration;
  }
}
