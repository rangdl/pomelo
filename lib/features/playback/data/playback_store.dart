import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../shared/models/track.dart';
import '../../library/data/database.dart';
import '../../library/data/track_library_repository.dart';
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
///
/// 落盘结构见 `PlaybackQueue` / `PlaybackCursors` 两张表；本类只作为
/// **内存模型与备份交换格式**存在（备份包的 JSON 形状保持不变）。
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
      try {
        queue.add(trackFromStored(map));
      } catch (_) {
        // 单条损坏跳过：一条坏数据不该让整份恢复失败。
      }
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

/// 单行游标的哨兵主键。
const int _cursorId = 1;

/// 读取上次的播放快照；不存在或损坏时返回 null。
///
/// 数据在 `library.sqlite` 里，拆成两张表：
/// - `playback_queue_items`：队列，按 `position` 排序；已入库曲目只存 `track_id`，
///   未入库曲目存 `track_json`；
/// - `playback_cursors`：单行，索引 / 位置 / 时长 / 模式。
///
/// 旧版本（v2 的 `snapshots` 整份 JSON）已由数据库 v6→v7 迁移搬进这两张表，
/// 这里不再回落旧行。
Future<PlaybackSnapshot?> loadPlaybackSnapshot({
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();

  final cursor = await (db.select(
    db.playbackCursors,
  )..where((c) => c.id.equals(_cursorId))).getSingleOrNull();
  if (cursor == null) return null;

  final rows = await (db.select(
    db.playbackQueueItems,
  )..orderBy([(r) => OrderingTerm.asc(r.position)])).get();
  final queue = <Track>[];
  for (final row in rows) {
    try {
      final track = await _resolveQueueTrack(db, row);
      if (track != null) queue.add(track);
    } catch (_) {
      // 单条损坏跳过，不让整份恢复失败。
    }
  }
  if (queue.isEmpty) return null;
  return PlaybackSnapshot(
    queue: queue,
    index: cursor.queueIndex.clamp(0, queue.length - 1),
    mode: PlayMode.values.firstWhere(
      (m) => m.name == cursor.mode,
      orElse: () => PlayMode.listLoop,
    ),
    position: Duration(
      milliseconds: cursor.positionMs < 0 ? 0 : cursor.positionMs,
    ),
    duration: cursor.durationMs == null || cursor.durationMs! <= 0
        ? null
        : Duration(milliseconds: cursor.durationMs!),
  );
}

Future<Track?> _resolveQueueTrack(
  LibraryDatabase db,
  PlaybackQueueItemRow row,
) async {
  final trackId = row.trackId;
  if (trackId != null) {
    final loaded = await TrackLibraryRepository(db).loadTrack(trackId);
    if (loaded != null) return loaded;
  }
  final json = row.trackJson;
  if (json == null || json.trim().isEmpty) return null;
  final decoded = jsonDecode(json);
  if (decoded is! Map) return null;
  return trackFromStored(<String, dynamic>{
    for (final e in decoded.entries) '${e.key}': e.value,
  });
}

/// 保存整份快照：队列 + 游标一次性写入。
///
/// 备份恢复等「低频、要求原子」的场合用它；运行期的高频位置变化请用
/// [savePlaybackCursor]，不要整份重写。
Future<void> savePlaybackSnapshot(
  PlaybackSnapshot snapshot, {
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();
  await db.transaction(() async {
    await _replaceQueue(db, snapshot.queue);
    await _writeCursor(
      db,
      queueIndex: snapshot.index,
      position: snapshot.position,
      duration: snapshot.duration,
      mode: snapshot.mode,
    );
  });
}

/// 只写队列结构（加歌 / 删歌 / 排序 / 清空）。
///
/// 用事务「先删后插」：中途失败不会留下半新半旧的队列。
Future<void> savePlaybackQueue(
  List<Track> queue, {
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();
  await db.transaction(() => _replaceQueue(db, queue));
}

/// 只写播放游标（索引 / 位置 / 时长 / 模式）。
///
/// 每次只动一行整数，不序列化任何 JSON——这是拆表的核心收益。
Future<void> savePlaybackCursor({
  required int queueIndex,
  required Duration position,
  Duration? duration,
  required PlayMode mode,
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();
  await _writeCursor(
    db,
    queueIndex: queueIndex,
    position: position,
    duration: duration,
    mode: mode,
  );
}

/// 清空播放上下文（用户主动清空队列）。
Future<void> clearPlaybackSnapshot({LibraryDatabase? database}) async {
  final db = database ?? await LibraryDatabase.open();
  await db.transaction(() async {
    await db.delete(db.playbackQueueItems).go();
    await db.delete(db.playbackCursors).go();
  });
}

// ---------------------------------------------------------------------------
// 内部
// ---------------------------------------------------------------------------

Future<void> _replaceQueue(LibraryDatabase db, List<Track> queue) async {
  await db.delete(db.playbackQueueItems).go();
  if (queue.isEmpty) return;
  // `track_id` 有外键约束：队列里可能缓存着已被媒体库清掉的曲目 id
  // （如备份恢复/清空媒体库后内存队列尚未刷新）。这类项退化为存
  // `track_json`，否则整次队列写入会外键失败。
  final referencedIds = {
    for (final t in queue)
      if (t.id != null) t.id!,
  };
  final existingIds = <int>{};
  if (referencedIds.isNotEmpty) {
    final rows = await db
        .customSelect(
          'SELECT id FROM tracks WHERE id IN '
          '(${List.filled(referencedIds.length, '?').join(',')})',
          variables: [for (final id in referencedIds) Variable.withInt(id)],
        )
        .get();
    for (final row in rows) {
      existingIds.add(row.read<int>('id'));
    }
  }
  await db.batch((batch) {
    batch.insertAll(db.playbackQueueItems, [
      for (var i = 0; i < queue.length; i++)
        PlaybackQueueItemsCompanion.insert(
          position: Value(i),
          trackId: Value(
            queue[i].id != null && existingIds.contains(queue[i].id)
                ? queue[i].id
                : null,
          ),
          trackJson: Value(
            queue[i].id == null || !existingIds.contains(queue[i].id)
                ? jsonEncode(trackToJson(queue[i]))
                : null,
          ),
        ),
    ]);
  });
}

Future<void> _writeCursor(
  LibraryDatabase db, {
  required int queueIndex,
  required Duration position,
  required Duration? duration,
  required PlayMode mode,
}) {
  return db
      .into(db.playbackCursors)
      .insertOnConflictUpdate(
        PlaybackCursorsCompanion.insert(
          id: const Value(_cursorId),
          queueIndex: queueIndex,
          positionMs: position.inMilliseconds,
          durationMs: Value(duration?.inMilliseconds),
          mode: mode.name,
        ),
      );
}
