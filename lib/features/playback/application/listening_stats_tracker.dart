import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../library/data/track_library_repository.dart';
import '../../library/domain/listening_stats.dart';
import '../../plugins/presentation/library_providers.dart';
import '../presentation/playback_providers.dart';

/// 把播放位置流累计成听歌统计。
///
/// 采集放在这里而不是播放器里：播放器只管出声，统计是跨 feature 的业务
/// 数据；放在 application 层也方便单测（可注入假仓库与假位置流）。
///
/// 写库频率：位置流约 1s 一条，**不逐条写**——内存里累计，每 5s 或切歌/
/// 暂停时写一次（与播放游标 5s 节流一致，避免每秒整表写盘）。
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

  /// 当前累计归属的曲目。
  Track? _track;
  String _sessionKey = '';
  Duration? _lastPosition;
  Duration _accumulated = Duration.zero;
  Timer? _flushTimer;
  bool _dirty = false;

  void start() {
    _posSub = positionStream.listen(_onPosition);
    _playSub = playingStream.listen((playing) {
      if (!playing) {
        // 暂停：把已累计的时长结算落盘，避免暂停后长时间不写丢进度。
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
    return '${track.pluginId ?? ''}:${track.id}:${track.title}';
  }

  static int _trackIdOf(Track? track) => int.tryParse(track?.id ?? '') ?? 0;

  void _onPosition(Duration position) {
    final track = currentTrack();
    final key = _keyOf(track);
    final lastKey = _sessionKey;
    if (lastKey.isEmpty) {
      // 首次位置事件：只建立会话，不当作切歌。
      _track = track;
      _sessionKey = key;
      _lastPosition = position;
      return;
    }
    if (key != lastKey) {
      // 切歌：先把上一首累计的结算掉，再开启新会话。
      unawaited(_flushCurrent());
      _track = track;
      _sessionKey = key;
      _lastPosition = position;
      _accumulated = Duration.zero;
      return;
    }
    final last = _lastPosition;
    _lastPosition = position;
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
    try {
      await repo.recordListening(
        at: now(),
        listened: listened,
        trackId: _trackIdOf(track),
        validPlay: false,
      );
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '写入听歌统计失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }
}

/// 曲目播放结束后上报「本次播放是否有效」。
///
/// 由播放完成路径调用：`looksTruncated` 为 true 时不记有效播放，避免
/// 30 秒试听片段被算成一次完整收听。
Future<void> reportPlaybackCompleted({
  required TrackLibraryRepository repo,
  required Track track,
  required Duration listened,
  required bool truncated,
  DateTime? at,
}) async {
  if (truncated) return;
  if (!isValidPlay(listened: listened, trackDuration: track.duration)) return;
  try {
    await repo.recordListening(
      at: at ?? DateTime.now(),
      listened: Duration.zero,
      trackId: int.tryParse(track.id) ?? 0,
      validPlay: true,
    );
  } catch (e) {
    AppLogger.instance.warn(
      LogModule.playback,
      '写入有效播放失败',
      fields: {'kind': describeError(e)},
      exception: e,
    );
  }
}

/// 启动统计采集：在 App 顶层 watch 一次长期生效。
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
