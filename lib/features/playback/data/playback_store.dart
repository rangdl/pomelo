import 'dart:convert';

import '../../../shared/models/track.dart';
import '../../library/data/database.dart';
import '../../plugins/compat/track_adapter.dart';
import '../domain/play_mode.dart';

/// 播放状态的本地快照：上次的播放队列、当前曲目、播放模式与播放位置。
///
/// 只做「恢复上下文」，不做「自动开声」：重启 App 后恢复队列与高亮的当前曲，
/// 但需要用户点一下才播放，避免一打开就外放。
///
/// [position] 是上次退出时的播放进度。重启后引擎里并没有加载媒体，
/// 进度条若只看引擎会显示 0；带上它，界面与歌词才能停在正确位置。
///
/// [duration] 是上次**实际播放时**引擎解析出的总时长。有些插件（如酷狗）
/// 返回的条目本身不带时长，重启后既没有引擎也没有元信息，总时长就会显示
/// 00:00；把它一并存下来，冷启动恢复时才有可用值。
class PlaybackSnapshot {
  const PlaybackSnapshot({
    required this.queue,
    required this.index,
    required this.mode,
    this.position = Duration.zero,
    this.duration,
  });

  /// 当前落盘格式版本；缺失时按旧格式（插件形状 Map）迁移。
  static const int schemaVersion = 2;

  final List<Track> queue;
  final int index;
  final PlayMode mode;

  /// 上次退出时的播放位置。
  final Duration position;

  /// 上次播放时引擎解析出的总时长；未知时为 null。
  final Duration? duration;

  Map<String, dynamic> toJson() => {
    'schemaVersion': schemaVersion,
    'queue': [for (final track in queue) trackToJson(track)],
    'index': index,
    'mode': mode.name,
    'positionMs': position.inMilliseconds,
    if (duration != null) 'durationMs': duration!.inMilliseconds,
  };

  static PlaybackSnapshot? fromJson(Map<String, dynamic> json) {
    final rawQueue = json['queue'];
    if (rawQueue is! List) return null;
    final queue = <Track>[];
    for (final entry in rawQueue.whereType<Map>()) {
      final map = <String, dynamic>{
        for (final e in entry.entries) '${e.key}': e.value,
      };
      queue.add(trackFromStored(map));
    }
    if (queue.isEmpty) return null;
    final index = (json['index'] is int)
        ? json['index'] as int
        : int.tryParse('${json['index'] ?? 0}') ?? 0;
    final modeName = json['mode'] as String?;
    final mode = PlayMode.values.firstWhere(
      (m) => m.name == modeName,
      orElse: () => PlayMode.listLoop,
    );
    final rawPos = json['positionMs'];
    final posMs = rawPos is int ? rawPos : int.tryParse('${rawPos ?? 0}') ?? 0;
    final rawDur = json['durationMs'];
    final durMs = rawDur is int ? rawDur : int.tryParse('${rawDur ?? 0}') ?? 0;
    return PlaybackSnapshot(
      queue: queue,
      index: index.clamp(0, queue.length - 1),
      mode: mode,
      position: Duration(milliseconds: posMs < 0 ? 0 : posMs),
      duration: durMs > 0 ? Duration(milliseconds: durMs) : null,
    );
  }
}

/// 读取上次的播放快照；不存在或损坏时返回 null。
///
/// 数据在 `library.sqlite` 的 `snapshots` 表里（`kind='playback'`）。
/// 曾经是 `playback_state.json` 文件，与备份各读各的，恢复后看不见。
Future<PlaybackSnapshot?> loadPlaybackSnapshot({
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();
  final row = await (db.select(
    db.snapshots,
  )..where((s) => s.kind.equals('playback'))).getSingleOrNull();
  if (row == null) return null;
  final decoded = jsonDecode(row.payload);
  if (decoded is! Map) return null;
  return PlaybackSnapshot.fromJson(Map<String, dynamic>.from(decoded));
}

/// 保存播放快照（失败静默，不影响本次会话）。
Future<void> savePlaybackSnapshot(
  PlaybackSnapshot snapshot, {
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();
  await db
      .into(db.snapshots)
      .insertOnConflictUpdate(
        SnapshotsCompanion.insert(
          kind: 'playback',
          payload: jsonEncode(snapshot.toJson()),
        ),
      );
}
