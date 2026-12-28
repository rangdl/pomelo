part of '../audio_player_service.dart';

/// 恢复进度状态：应用重启后引擎里没有媒体时，用快照里的进度与时长兜底。
extension ResumeStateExt on AudioPlayerService {
  /// 设置恢复状态（启动时由快照注入）。
  void _setResumeState(String id, Duration position, {Duration? duration}) {
    _resumeItemId = id;
    _resumePosition = position.isNegative ? Duration.zero : position;
    _resumeDuration = duration;
  }

  /// 该曲目是否需要从恢复进度续播；不需要时返回 null。
  Duration? _resumePositionFor(String id) {
    if (id.isEmpty || id != _resumeItemId) return null;
    return _resumePosition > Duration.zero ? _resumePosition : null;
  }

  /// 清空恢复进度（已经真正 seek 过之后调用）。
  void _clearResumeState() {
    _resumePosition = Duration.zero;
    _resumeItemId = null;
    _resumeDuration = null;
  }

  /// UI 看到的位置：引擎里没有加载媒体时用恢复进度兜底。
  Duration get _displayPosition {
    final live = _player.state.position;
    if (_loadedId != null) return live;
    return _resumePosition > live ? _resumePosition : live;
  }

  /// 有效时长：优先用引擎（mpv）解析出的真实时长；拿不到时（部分网络流
  /// 解析不出容器时长，会一直是 0）退回媒体元信息里带的时长，保证进度条
  /// 可拖动、总时长有显示。
  ///
  /// 注意：部分流 mpv 不再发射 duration 事件，UI 侧应把 [effectiveDuration]
  /// 作为 StreamBuilder 的 initialData，否则兜底值不会被渲染。
  Duration get _effectiveDuration {
    final d = _player.state.duration;
    if (d > Duration.zero) return d;
    final meta = mediaItem.value?.duration;
    if (meta != null && meta > Duration.zero) return meta;
    // 重启后既没有媒体也没有 MediaItem：用恢复曲目自带的时长兜底。
    return _resumeDuration ?? Duration.zero;
  }
}
