part of '../audio_player_service.dart';

/// 与系统媒体控制（通知栏 / 锁屏 / SMTC）的桥接：
/// MediaItem、playbackState、锁屏歌词、队列位置。
extension SystemMediaBridgeExt on AudioPlayerService {
  /// Windows 媒体控制（SMTC）的错误接入运行日志。
  ///
  /// 媒体卡片是「装饰性」的：SMTC 不可用（Windows N 版缺媒体组件）时
  /// 播放照常，但用户会看到「媒体键按了没反应」。没有这条日志，排查时
  /// 连「SMTC 有没有初始化成功」都无从判断。
  void _wireWindowsMediaControls() {
    if (!Platform.isWindows) return;
    AudioServiceWin.onError = (method, message) {
      AppLogger.instance.warn(
        LogModule.playback,
        'Windows 媒体控制调用失败',
        fields: {'method': method, 'reason': elide(message, max: 160)},
      );
    };
    AppLogger.instance.info(
      LogModule.playback,
      'Windows 媒体控制已接入',
      fields: {'aumid': kPomeloAumid},
    );
  }

  /// open 时把元信息写入 MediaItem 并刷新系统状态。
  void _applyOpenMediaMeta(MediaMeta meta) {
    // 记住原始元信息：控制中心歌词联动时需要还原「歌名 - 歌手」文本。
    _baseMeta = meta;
    _lockScreenLyric = null;
    mediaItem.add(
      MediaItem(
        id: meta.id,
        title: meta.title,
        artist: meta.artist,
        album: meta.album,
        artUri: meta.artUri,
        duration: meta.duration,
      ),
    );
    _broadcastState();
  }

  /// 仅位置/缓冲变化时的轻量广播。
  ///
  /// mpv 的位置流高频发射（每秒数次），每次都重建完整的 controls 列表与
  /// processingState 开销可观。这里只更新位置/缓冲两个字段，其它沿用上一次
  /// 全量广播的结果。
  void _broadcastPositionOnly() {
    final prev = playbackState.value;
    if (prev.processingState == AudioProcessingState.idle) {
      // 没曲目时位置无意义，也避免给空闲态塞脏位置。
      return;
    }
    final state = _player.state;
    playbackState.add(
      prev.copyWith(
        updatePosition: state.position,
        bufferedPosition: state.buffer > state.position
            ? state.buffer
            : state.position,
      ),
    );
  }

  void _broadcastState() {
    final hasItem = mediaItem.value != null;
    final state = _player.state;
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (state.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          MediaControl.stop,
        ],
        systemActions: const {MediaAction.seek},
        androidCompactActionIndices: const [0, 1, 2],
        // 暂停不等于空闲：只有「没有曲目」才是 idle，暂停仍是 ready，
        // 否则系统的播放/暂停状态会来回跳变。
        processingState: !hasItem
            ? AudioProcessingState.idle
            : state.completed
            ? AudioProcessingState.completed
            : state.buffering
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
        playing: state.playing,
        updatePosition: state.position,
        // 缓冲进度用 mpv 自报的缓冲位置，不再拿总时长冒充。
        bufferedPosition: state.buffer > state.position
            ? state.buffer
            : state.position,
        speed: state.rate,
        queueIndex: _queueIndex,
      ),
    );
  }

  /// 更新队列位置（通知栏「上一首/下一首」高亮用）。
  void _updateQueueIndex(int index) {
    _queueIndex = index;
    _broadcastState();
  }

  /// 把 mpv 解析出的真实时长补回 [mediaItem]。
  ///
  /// 系统媒体控制（Windows SMTC、Android 通知、iOS 锁屏）的时间轴端点
  /// 只认 `MediaItem.duration`，不看播放器内部的 `effectiveDuration`。
  /// 网络流的插件元数据经常不带时长（`Track.duration` 为空），此时
  /// `MediaItem.duration` 是 null，系统收到的 `EndTime` 就是 0——表现
  /// 为**媒体卡片上的进度条可见但拖不动**，因为可拖范围是 [0, 0]。
  ///
  /// 只在时长确实变化时重发，避免每次 duration 事件都重建 MediaItem
  /// （部分流会反复发射同一值）。
  ///
  /// 只认引擎自报的时长，**不**走 [effectiveDuration] 的 `_resumeDuration`
  /// 兜底：那个值是「重启后还没播放」时给 UI 用的旧曲目时长，把它写进
  /// 新曲目的 MediaItem 会让系统时间轴显示上一首的长度。
  ///
  /// 另外要求 `_loadedId` 与当前 MediaItem 对应：换曲瞬间引擎里可能还
  /// 残留上一首的时长，此时新曲目的 MediaItem 已经就位，不设这道闸就会
  /// 把旧时长钉到新曲目上（时间轴端点错、进度条比例全错）。
  void _syncMediaItemDuration() {
    final current = mediaItem.value;
    if (current == null) return;
    final total = _player.state.duration;
    if (!MediaItemDurationSync.shouldApply(
      engineDuration: total,
      currentDuration: current.duration,
      loadedId: _loadedId,
      mediaItemId: current.id,
    )) {
      return;
    }
    mediaItem.add(current.copyWith(duration: total));
  }

  /// 控制中心 / 锁屏媒体卡的歌词联动。
  ///
  /// [mode] 为 off 时恢复原始「歌名 / 歌手」；[title] 把歌词放歌名位置、
  /// 歌手位置显示「歌名 - 歌手」；[artist] 反之。歌词行未变化时不更新。
  /// 仅 iOS 有实际效果（Android 通知栏布局由系统决定）。
  void _applyLockScreenLyric(LockScreenLyricMode mode, String? lyric) {
    final base = _baseMeta;
    if (base == null) return;
    final artistLabel = base.artist.isEmpty
        ? base.title
        : '${base.title} - ${base.artist}';

    final String title;
    final String artist;
    final String? newLyric;
    switch (mode) {
      case LockScreenLyricMode.off:
        title = base.title;
        artist = base.artist;
        newLyric = null;
      case LockScreenLyricMode.title:
        title = (lyric == null || lyric.trim().isEmpty)
            ? base.title
            : lyric.trim();
        artist = artistLabel;
        newLyric = title;
      case LockScreenLyricMode.artist:
        title = artistLabel;
        artist = (lyric == null || lyric.trim().isEmpty)
            ? base.artist
            : lyric.trim();
        newLyric = artist;
    }
    // 歌词与模式都没变化时跳过，避免高频位置回调反复重建 MediaItem。
    if (newLyric == _lockScreenLyric &&
        mediaItem.value?.title == title &&
        mediaItem.value?.artist == artist) {
      return;
    }
    _lockScreenLyric = newLyric;
    final current = mediaItem.value;
    if (current == null) return;
    mediaItem.add(
      current.copyWith(title: title, artist: artist, album: base.album),
    );
  }
}
