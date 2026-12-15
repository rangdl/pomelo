import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../library/data/track_library_repository.dart';
import '../../library/domain/listening_stats.dart';
import '../../plugins/presentation/library_providers.dart';
import '../presentation/playback_providers.dart';

/// 把播放位置流累计成播放记录。
///
/// **一次播放会话对应 `play_history` 一行**：会话开始时插入记录，
/// 之后每 5s 或暂停 / 切歌 / 结束 / dispose 时更新同一行的累计时长与
/// 有效播放标记。历史列表与听歌统计都从这张表派生。
class ListeningStatsTracker {
  ListeningStatsTracker({
    required this.repo,
    required this.positionStream,
    required this.playingStream,
    required this.currentTrack,
    this.now = DateTime.now,
  });

  final TrackLibraryRepository repo;
  final Stream<Duration> positionStream;
  final Stream<bool> playingStream;
  final Track? Function() currentTrack;
  final DateTime Function() now;

  static const Duration flushInterval = Duration(seconds: 5);

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<bool>? _playSub;

  /// 当前会话归属的曲目。
  Track? _track;
  String _sessionKey = '';
  Duration? _lastPosition;
  Duration _accumulated = Duration.zero;
  Timer? _flushTimer;
  bool _dirty = false;

  /// 当前会话已落库的记录 id；null 表示尚未建立（或已结算）。
  int? _recordId;

  /// 会话开始时间：首次位置事件时确定，之后不再变。
  DateTime? _sessionStartedAt;

  /// 本会话是否已播到曲尾（用于 `play_history.completed`）。
  bool _completed = false;

  void start() {
    _posSub = positionStream.listen(_onPosition);
    _playSub = playingStream.listen((playing) {
      if (!playing) {
        unawaited(_flushCurrent());
      }
    });
  }

  void dispose() {
    _posSub?.cancel();
    _playSub?.cancel();
    _flushTimer?.cancel();
    _flushTimer = null;
    unawaited(_flushCurrent());
  }

  static String _keyOf(Track? track) {
    if (track == null) return '';
    final identity = track.identity;
    if (identity.isNotEmpty) return identity;
    return '${track.pluginId ?? ''}:${track.id ?? track.title}';
  }

  void _startSession(Track? track, String key, Duration position) {
    _track = track;
    _sessionKey = key;
    _lastPosition = position;
    _accumulated = Duration.zero;
    _recordId = null;
    _sessionStartedAt = now();
    _completed = false;
    _dirty = false;
  }

  void _onPosition(Duration position) {
    final track = currentTrack();
    final key = _keyOf(track);
    final lastKey = _sessionKey;
    if (lastKey.isEmpty) {
      // 首次位置事件：只建立会话，不当作切歌。
      _startSession(track, key, position);
      return;
    }
    if (key != lastKey) {
      // 切歌：先把上一首累计的结算掉，再开启新会话。
      unawaited(_flushCurrent());
      _startSession(track, key, position);
      return;
    }
    final last = _lastPosition;
    _lastPosition = position;
    // 到达曲尾：之后的记录要带 completed。mpv 在完成后可能把位置清零，
    // 所以只认「这一次看到的位置」，不回看历史最大值。
    final duration = track?.duration;
    if (duration != null &&
        duration > Duration.zero &&
        position >= duration - const Duration(seconds: 1)) {
      _completed = true;
    }
    if (last == null || position <= last) return;
    final delta = position - last;
    // 拖动 seek 会一次跳很远：单次增量超过 10s 不当作真实收听时长。
    if (delta > const Duration(seconds: 10)) return;
    _accumulated += delta;
    _dirty = true;
    _flushTimer ??= Timer(flushInterval, () {
      _flushTimer = null;
      if (_dirty) unawaited(_flushCurrent());
    });
  }

  Future<void> _flushCurrent() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_accumulated <= Duration.zero) {
      _dirty = false;
      return;
    }
    // 同步取走累计与归属曲目：后续 await 期间可能切歌，位置事件会改写
    // _accumulated / _track，必须用取走时的快照写库。
    final listened = _accumulated;
    final track = _track;
    _accumulated = Duration.zero;
    _dirty = false;
    final trackId = track?.id;
    if (trackId == null) return;
    try {
      final recordId = _recordId;
      if (recordId == null) {
        _recordId = await repo.recordPlay(
          trackId: trackId,
          playedAt: _sessionStartedAt ?? now(),
          listened: listened,
          validPlay: isValidPlay(
            listened: listened,
            trackDuration: track?.duration,
          ),
          completed: _completed,
        );
      } else {
        // 增量交给仓库累加：listened_ms 在原值上相加，valid/completed 只升不降。
        await repo.updatePlay(
          id: recordId,
          listened: listened,
          trackDuration: track?.duration,
          completed: _completed,
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '写入播放记录失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }
}

/// 启动播放记录采集：在 App 顶层 watch 一次长期生效。
final listeningStatsTrackerProvider = Provider<void>((ref) {
  final player = ref.read(audioPlayerProvider);
  final repo = ref.watch(trackLibraryRepositoryProvider).value;
  if (repo == null) return;
  final tracker = ListeningStatsTracker(
    repo: repo,
    positionStream: player.positionStream,
    playingStream: player.playingStream,
    currentTrack: () => ref.read(nowPlayingProvider),
  );
  tracker.start();
  ref.onDispose(tracker.dispose);
});
