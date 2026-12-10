import 'dart:convert';

import 'package:drift/drift.dart';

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
/// - `playback_queue`：队列，按 `position` 排序；
/// - `playback_cursors`：单行，索引 / 位置 / 时长 / 模式。
///
/// **兼容旧格式**：v2 及之前整份 JSON 存在 `snapshots(kind='playback')`。
/// 新表没有游标时回落到旧行，读到后顺手回填到新表（懒迁移）。这样
/// `JsonToSqliteMigrator` 在库升级**之后**才写入的旧快照也能被接住——
/// 它写入时新表已经建好、但还没有数据。
Future<PlaybackSnapshot?> loadPlaybackSnapshot({
  LibraryDatabase? database,
}) async {
  final db = database ?? await LibraryDatabase.open();

  final cursor = await (db.select(
    db.playbackCursors,
  )..where((c) => c.id.equals(_cursorId))).getSingleOrNull();
  if (cursor != null) {
    final rows = await (db.select(
      db.playbackQueue,
    )..orderBy([(r) => OrderingTerm.asc(r.position)])).get();
    final queue = <Track>[];
    for (final row in rows) {
      try {
        final decoded = jsonDecode(row.trackJson);
        if (decoded is! Map) continue;
        queue.add(
          trackFromStored(<String, dynamic>{
            for (final e in decoded.entries) '${e.key}': e.value,
          }),
        );
      } catch (_) {
        // 单条损坏跳过，不让整份恢复失败。
      }
    }
    if (queue.isNotEmpty) {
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
  }

  // 新表没有数据：回落到旧格式，并回填。
  final legacy = await _loadLegacySnapshot(db);
  if (legacy == null) return null;
  await _backfill(db, legacy);
  return legacy;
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
    await db.delete(db.playbackQueue).go();
    await db.delete(db.playbackCursors).go();
    await (db.delete(
      db.snapshots,
    )..where((s) => s.kind.equals('playback'))).go();
  });
}

// ---------------------------------------------------------------------------
// 内部
// ---------------------------------------------------------------------------

Future<void> _replaceQueue(LibraryDatabase db, List<Track> queue) async {
  await db.delete(db.playbackQueue).go();
  if (queue.isEmpty) return;
  await db.batch((batch) {
    batch.insertAll(db.playbackQueue, [
      for (var i = 0; i < queue.length; i++)
        PlaybackQueueCompanion.insert(
          position: Value(i),
          trackJson: jsonEncode(trackToJson(queue[i])),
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

Future<PlaybackSnapshot?> _loadLegacySnapshot(LibraryDatabase db) async {
  final row = await (db.select(
    db.snapshots,
  )..where((s) => s.kind.equals('playback'))).getSingleOrNull();
  if (row == null) return null;
  final decoded = jsonDecode(row.payload);
  if (decoded is! Map) return null;
  return PlaybackSnapshot.fromJson(Map<String, dynamic>.from(decoded));
}

/// 把旧格式快照回填到新表；失败不影响本次读取。
Future<void> _backfill(LibraryDatabase db, PlaybackSnapshot snapshot) async {
  try {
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
  } catch (_) {
    // 回填是优化项：失败时下次读取仍会走旧行。
  }
}
