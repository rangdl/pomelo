import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../plugins/compat/track_adapter.dart';
import '../../library/data/database.dart';
import '../../playback/data/playback_store.dart';

/// 备份用的「section ↔ SQLite」双向转换。
///
/// 备份包对外格式**不变**：仍然是 `favorites: [...]`、`plugins: [...]`
/// 这类 JSON 结构，旧版本 App 仍能恢复。变化只在本地读写：从文件换成库表。
///
/// 为什么不直接把 `.sqlite` 文件塞进备份包：跨平台可移植性差、schema
/// 升级会打架，也违背「备份只含用户数据」的设计。
class LibraryBackupSections {
  LibraryBackupSections(this._db);

  final LibraryDatabase _db;

  static const String favorite = 'favorite';
  static const String history = 'history';

  // ---- 导出 ----

  /// 收藏 / 历史的导出格式：曲目 JSON 数组（与旧 `LibraryStore` 的
  /// `{items: [...]}` 内层一致，便于旧版本恢复）。
  Future<List<Map<String, dynamic>>> exportTracks(String kind) async {
    final entries =
        await (_db.select(_db.libraryEntries)
              ..where((e) => e.kind.equals(kind))
              ..orderBy([(e) => OrderingTerm.asc(e.position)]))
            .get();
    final out = <Map<String, dynamic>>[];
    for (final entry in entries) {
      final track = await _loadTrack(entry.trackId);
      if (track != null) out.add(trackToJson(track));
    }
    return out;
  }

  /// 插件记录导出：整条 `PluginRecord.toJson()` 数组。
  ///
  /// 顺序与原地一致（按 `position` 升序），恢复回去时插件的排列不会变。
  Future<List<Map<String, dynamic>>> exportPlugins() async {
    final rows = await (_db.select(
      _db.plugins,
    )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
    return [for (final row in rows) ?_decodeMap(row.payload)];
  }

  /// 播放快照导出：原样返回 `PlaybackSnapshot.toJson()` 的对象。
  ///
  /// 队列与位置在库里已拆成两张表（`playback_queue` / `playback_cursors`），
  /// 但**备份包的 JSON 形状保持不变**——旧版本 App 仍能恢复，用户换版本
  /// 不会丢播放上下文。运行时与备份共用同一个 `PlaybackSnapshot` 模型，
  /// 不做两套读取（见 docs/pitfalls.md §13）。
  Future<Map<String, dynamic>?> exportPlayback() async {
    final snapshot = await loadPlaybackSnapshot(database: _db);
    return snapshot?.toJson();
  }

  // ---- 导入 ----

  /// 覆盖收藏 / 历史。
  ///
  /// 先清空该类条目，再逐条插入。曲目走**直接插入**而不是入库匹配：
  /// 备份里的数据是用户已有的实体，重跑匹配可能把两条合并成一条，
  /// 改变用户已经习惯的收藏列表。
  Future<void> importTracks(String kind, List<dynamic> entries) async {
    await (_db.delete(
      _db.libraryEntries,
    )..where((e) => e.kind.equals(kind))).go();
    var position = 0;
    for (final item in entries) {
      if (item is! Map) continue;
      final map = <String, dynamic>{
        for (final e in item.entries) '${e.key}': e.value,
      };
      final Track track;
      try {
        track = trackFromStored(map);
      } catch (_) {
        continue;
      }
      if (track.id.isEmpty) continue;
      final trackId = await _insertTrack(track);
      await _db
          .into(_db.libraryEntries)
          .insert(
            LibraryEntriesCompanion.insert(
              kind: kind,
              trackId: trackId,
              position: position,
            ),
          );
      position++;
    }
  }

  /// 覆盖插件记录。
  ///
  /// 按数组顺序写 `position`：备份里的排列就是用户当时看到的顺序。
  Future<void> importPlugins(List<dynamic> entries) async {
    await _db.delete(_db.plugins).go();
    var position = 0;
    for (final item in entries) {
      if (item is! Map) continue;
      final id = '${item['id'] ?? ''}';
      if (id.isEmpty) continue;
      await _db
          .into(_db.plugins)
          .insertOnConflictUpdate(
            PluginsCompanion.insert(
              id: id,
              payload: jsonEncode({
                for (final e in item.entries) '${e.key}': e.value,
              }),
              enabled: Value(item['enabled'] != false),
              position: Value(position),
            ),
          );
      position++;
    }
  }

  /// 覆盖播放快照。
  ///
  /// 走与运行时相同的 `PlaybackSnapshot` 模型写入拆表结构；同时保留旧
  /// `snapshots` 行，回退旧版本时仍能读到。
  Future<void> importPlayback(Map<String, dynamic> payload) async {
    final snapshot = PlaybackSnapshot.fromJson(payload);
    if (snapshot == null) return;
    await savePlaybackSnapshot(snapshot, database: _db);
    // 旧版本读的是这一行；写上成本极低，只在恢复备份时发生。
    await _db
        .into(_db.snapshots)
        .insertOnConflictUpdate(
          SnapshotsCompanion.insert(
            kind: 'playback',
            payload: jsonEncode(payload),
          ),
        );
  }

  // ---- 快照（恢复前的回滚点） ----

  /// 把当前四个 section 导出成一份 JSON，作为恢复失败时的回滚点。
  Future<Map<String, dynamic>> snapshot() async => {
    'favorites': await exportTracks(favorite),
    'history': await exportTracks(history),
    'plugins': await exportPlugins(),
    'playback': await exportPlayback(),
  };

  /// 用快照覆盖回库（尽力而为，逐项 try）。
  Future<void> restoreSnapshot(Map<String, dynamic> snapshot) async {
    final favorites = snapshot['favorites'];
    if (favorites is List) {
      await _tryRestore(() => importTracks(favorite, favorites));
    }
    final historyEntries = snapshot['history'];
    if (historyEntries is List) {
      await _tryRestore(() => importTracks(history, historyEntries));
    }
    final plugins = snapshot['plugins'];
    if (plugins is List) {
      await _tryRestore(() => importPlugins(plugins));
    }
    final playback = snapshot['playback'];
    if (playback is Map) {
      await _tryRestore(
        () => importPlayback(Map<String, dynamic>.from(playback)),
      );
    }
  }

  static Future<void> _tryRestore(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      // 回滚尽力而为：一项失败不阻塞其它项。
    }
  }

  // ---- 内部 ----

  Future<Track?> _loadTrack(int id) async {
    final row = await (_db.select(
      _db.tracks,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    final sourceRows =
        await (_db.select(_db.trackSources)
              ..where((s) => s.trackId.equals(id))
              ..orderBy([(s) => OrderingTerm.asc(s.priority)]))
            .get();
    final variants =
        await (_db.select(_db.trackVariants)..where(
              (v) => v.sourcePk.isIn(
                sourceRows.isEmpty
                    ? const <int>[-1]
                    : sourceRows.map((r) => r.id),
              ),
            ))
            .get();
    final bySource = <int, List<TrackVariant>>{};
    for (final v in variants) {
      bySource
          .putIfAbsent(v.sourcePk, () => [])
          .add(
            TrackVariant(
              qualityKey: v.qualityKey,
              bitrate: v.bitrate,
              sampleRate: v.sampleRate,
              bitDepth: v.bitDepth,
              format: v.format,
              available: v.available,
            ),
          );
    }
    final artists = jsonDecode(row.artists);
    return Track(
      id: '${row.id}',
      title: row.title,
      artists: artists is List ? artists.map((e) => '$e').toList() : const [],
      album: row.album,
      artwork: row.artwork,
      duration: row.durationMs == null
          ? null
          : Duration(milliseconds: row.durationMs!),
      genre: row.genre,
      releaseDate: row.releaseDate,
      trackSources: [
        for (final s in sourceRows)
          TrackSource(
            id: s.sourceId,
            pluginId: s.pluginId,
            sourceKey: s.sourceKey,
            idSpace: SourceIdSpace.shared,
            raw: _decodeMap(s.raw) ?? const {},
            variants: bySource[s.id] ?? const <TrackVariant>[],
          ),
      ],
    );
  }

  Future<int> _insertTrack(Track track) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _db
        .into(_db.tracks)
        .insert(
          TracksCompanion.insert(
            title: track.title,
            artists: jsonEncode(track.artists),
            album: Value(track.album),
            artwork: Value(track.artwork),
            genre: Value(track.genre),
            releaseDate: Value(track.releaseDate),
            durationMs: Value(track.duration?.inMilliseconds),
            createdAt: now,
            updatedAt: now,
          ),
        );
    var priority = 0;
    for (final source in track.trackSources) {
      final sourcePk = await _db
          .into(_db.trackSources)
          .insert(
            TrackSourcesCompanion.insert(
              trackId: id,
              pluginId: source.pluginId ?? '',
              sourceKey: Value(source.sourceKey),
              sourceId: source.id,
              raw: Value(jsonEncode(source.raw)),
              matchKind: const Value('exact'),
              priority: Value(priority),
              createdAt: now,
            ),
          );
      priority++;
      for (final v in source.variants) {
        await _db
            .into(_db.trackVariants)
            .insert(
              TrackVariantsCompanion.insert(
                sourcePk: sourcePk,
                qualityKey: v.qualityKey,
                bitrate: Value(v.bitrate),
                sampleRate: Value(v.sampleRate),
                bitDepth: Value(v.bitDepth),
                format: Value(v.format),
                available: Value(v.available),
              ),
            );
      }
    }
    return id;
  }

  static Map<String, dynamic>? _decodeMap(String text) {
    if (text.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final e in decoded.entries) '${e.key}': e.value,
        };
      }
    } catch (_) {
      // 损坏的 JSON 视为无内容。
    }
    return null;
  }
}
