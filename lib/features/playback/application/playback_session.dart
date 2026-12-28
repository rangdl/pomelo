import '../../../shared/models/track.dart';

/// 一次播放会话（代次 + 曲目 + 是否自动切歌）。
class PlaybackSession {
  PlaybackSession({
    required this.generation,
    required this.item,
    required this.auto,
    this.phase = PlaybackSessionPhase.preparing,
  });

  final int generation;
  final Track item;
  final bool auto;

  /// 会话所处阶段（仅用于状态机表达与调试，不参与 UI 渲染）。
  PlaybackSessionPhase phase;
}

enum PlaybackSessionPhase { preparing, opening, playing, failed }

/// 播放会话追踪器：管理播放代次与当前活动会话。
///
/// 取链、打开都是异步的；快速连点 / 自动切歌时，旧请求晚到会覆盖新曲目。
/// 每次发起播放 [start] 生成新会话与代次，每个 await 之后用 [isStale]
/// 判断过期请求并直接丢弃。
class PlaybackSessionTracker {
  int _generation = 0;
  PlaybackSession? _active;

  /// 当前活动会话；null 表示没有进行中的播放会话。
  PlaybackSession? get active => _active;

  /// 当前代次（不新开一次播放）。
  int get currentGeneration => _generation;

  /// 开始一次新的播放会话。
  PlaybackSession start(Track item, {bool auto = false}) {
    final session = PlaybackSession(
      generation: ++_generation,
      item: item,
      auto: auto,
    );
    _active = session;
    return session;
  }

  /// 主动作废当前代次（如暂停未加载的曲目），使在途请求全部过期。
  void invalidate() {
    _generation++;
    _active = null;
  }

  /// [generation] 是否已过期。
  bool isStale(int generation) => generation != _generation;

  /// 会话是否仍是当前活动会话。
  bool isCurrent(PlaybackSession session) =>
      identical(_active, session) && !isStale(session.generation);

  /// 会话结束（仅在仍是活动会话时清除）。
  void finish(PlaybackSession session) {
    if (identical(_active, session)) _active = null;
  }
}
