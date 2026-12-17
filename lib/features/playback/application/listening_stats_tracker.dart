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
  Timer? _flushTimer;

  /// 当前播放会话；切歌即换代。每个会话独占自己的记录 id 与写队列，
  /// 上一首迟到的写回不会污染新会话。
  _ListeningSession? _session;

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
    _flushTimer?.cancel();
    _flushTimer = null;
    _session = _ListeningSession(
      track: track,
      key: key,
      startedAt: now(),
      lastPosition: position,
    );
  }

  void _onPosition(Duration position) {
    final track = currentTrack();
    final key = _keyOf(track);
    final session = _session;
    if (session == null || session.key.isEmpty) {
      // 首次位置事件：只建立会话，不当作切歌。
      _startSession(track, key, position);
      return;
    }
    if (key != session.key) {
      // 切歌：先把上一首累计的结算掉，再开启新会话。
      unawaited(_flushCurrent());
      _startSession(track, key, position);
      return;
    }
    final last = session.lastPosition;
    session.lastPosition = position;
    // 到达曲尾：之后的记录要带 completed。mpv 在完成后可能把位置清零，
    // 所以只认「这一次看到的位置」，不回看历史最大值。
    final duration = track?.duration;
    if (duration != null &&
        duration > Duration.zero &&
        position >= duration - const Duration(seconds: 1)) {
      session.completed = true;
    }
    if (last == null || position <= last) return;
    final delta = position - last;
    // 拖动 seek 会一次跳很远：单次增量超过 10s 不当作真实收听时长。
    if (delta > const Duration(seconds: 10)) return;
    session.accumulated += delta;
    session.dirty = true;
    _flushTimer ??= Timer(flushInterval, () {
      _flushTimer = null;
      if (_session?.dirty ?? false) unawaited(_flushCurrent());
    });
  }

  Future<void> _flushCurrent() {
    _flushTimer?.cancel();
    _flushTimer = null;
    final session = _session;
    if (session == null) return Future.value();
    if (session.accumulated <= Duration.zero) {
      session.dirty = false;
      return Future.value();
    }
    // 同步取走累计与归属曲目：后续写库期间位置事件会继续改写会话状态，
    // 必须用取走时的快照写库。
    final listened = session.accumulated;
    session.accumulated = Duration.zero;
    session.dirty = false;
    final track = session.track;
    final trackId = track?.id;
    if (trackId == null) return Future.value();
    final snapshot = _WriteSnapshot(
      trackId: trackId,
      trackDuration: track?.duration,
      playedAt: session.startedAt,
      listened: listened,
      validPlay: isValidPlay(
        listened: listened,
        trackDuration: track?.duration,
      ),
      completed: session.completed,
    );
    return session.enqueueWrite(() => _writeSession(session, snapshot));
  }

  Future<void> _writeSession(
    _ListeningSession session,
    _WriteSnapshot snapshot,
  ) async {
    try {
      final recordId = session.recordId;
      if (recordId == null) {
        final created = await repo.recordPlay(
          trackId: snapshot.trackId,
          playedAt: snapshot.playedAt,
          listened: snapshot.listened,
          validPlay: snapshot.validPlay,
          completed: snapshot.completed,
        );
        session.recordId = created;
      } else {
        // 增量交给仓库累加：listened_ms 在原值上相加，valid/completed 只升不降。
        await repo.updatePlay(
          id: recordId,
          listened: snapshot.listened,
          trackDuration: snapshot.trackDuration,
          completed: snapshot.completed,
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

/// 一个播放会话的独立状态与串行写队列。
class _ListeningSession {
  _ListeningSession({
    required this.track,
    required this.key,
    required this.startedAt,
    required this.lastPosition,
  });

  final Track? track;
  final String key;
  final DateTime startedAt;
  Duration? lastPosition;
  Duration accumulated = Duration.zero;
  bool completed = false;
  bool dirty = false;
  int? recordId;

  /// 写队列尾部：同一会话的多次 flush 串行执行，避免并发首次写入
  /// 生成两行记录（第二次 flush 能看到第一次拿到的 recordId）。
  Future<void> _writeTail = Future.value();

  Future<void> enqueueWrite(Future<void> Function() task) {
    final next = _writeTail.then((_) => task());
    _writeTail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }
}

class _WriteSnapshot {
  const _WriteSnapshot({
    required this.trackId,
    required this.trackDuration,
    required this.playedAt,
    required this.listened,
    required this.validPlay,
    required this.completed,
  });

  final int trackId;
  final Duration? trackDuration;
  final DateTime playedAt;
  final Duration listened;
  final bool validPlay;
  final bool completed;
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
