import 'dart:convert';

import 'package:drift/drift.dart';

import '../../library/data/database.dart';
import '../../playback/data/playback_store.dart';
import '../../plugins/compat/track_matcher.dart';

/// 备份用的「section ↔ SQLite」双向转换。
///
/// 备份恢复是**全量语义**：
/// - 勾选的范围导出全部数据，保留媒体库数字 `tracks.id`；
/// - 恢复时先清空该范围对应表，再按备份里的数字 id 原样写回；
/// - 不按 identity 匹配、不合并、不做增量；
/// - 未勾选的范围由调用方清空本地数据（见 `BackupRepository.import`）。
class LibraryBackupSections {
  LibraryBackupSections(this._db);

  final LibraryDatabase _db;

  // ---- 导出 ----

  /// 媒体库全量导出：`tracks` + `track_sources` + `track_variants`。
  ///
  /// 保留原始数字 id：下游表（收藏、播放记录、播放队列）的 `track_id`
  /// 直接引用这些 id，恢复时原样写回即可完整还原。
  Future<Map<String, dynamic>> exportLibrary() async {
    final trackRows =
        await (_db.select(_db.tracks)..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();
    final sourceRows =
        await (_db.select(
          _db.trackSources,
        )..orderBy([(s) => OrderingTerm.asc(s.id)])).get();
    final variantRows =
        await (_db.select(
          _db.trackVariants,
        )..orderBy([(v) => OrderingTerm.asc(v.id)])).get();
    return {
      'version': 1,
      'tracks': [
        for (final t in trackRows)
          {
            'id': t.id,
            'title': t.title,
            'artists': jsonDecode(t.artists),
            'album': t.album,
            'artwork': t.artwork,
            'genre': t.genre,
            'releaseDate': t.releaseDate,
            if (t.durationMs != null) 'durationMs': t.durationMs,
            'createdAt': t.createdAt,
            'updatedAt': t.updatedAt,
          },
      ],
      'sources': [
        for (final s in sourceRows)
          {
            'id': s.id,
            'trackId': s.trackId,
            'pluginId': s.pluginId,
            if (s.sourceKey != null) 'sourceKey': s.sourceKey,
            'sourceId': s.sourceId,
            'raw': s.rawPayload,
            'matchKind': s.matchKind,
            if (s.matchScore != null) 'matchScore': s.matchScore,
            'priority': s.priority,
            'createdAt': s.createdAt,
          },
      ],
      'variants': [
        for (final v in variantRows)
          {
            'id': v.id,
            'sourcePk': v.sourcePk,
            'qualityKey': v.qualityKey,
            if (v.bitrate != null) 'bitrate': v.bitrate,
            if (v.sampleRate != null) 'sampleRate': v.sampleRate,
            if (v.bitDepth != null) 'bitDepth': v.bitDepth,
            if (v.format != null) 'format': v.format,
            'available': v.available,
          },
      ],
    };
  }

  /// 收藏全量导出。
  Future<List<Map<String, dynamic>>> exportFavorites() async {
    final rows = await (_db.select(
      _db.favorites,
    )..orderBy([(f) => OrderingTerm.asc(f.position)])).get();
    return [
      for (final r in rows)
        {
          'trackId': r.trackId,
          'position': r.position,
          'createdAt': r.createdAt,
        },
    ];
  }

  /// 播放记录全量导出。
  Future<List<Map<String, dynamic>>> exportHistory() async {
    final rows = await (_db.select(
      _db.playHistory,
    )..orderBy([(h) => OrderingTerm.asc(h.id)])).get();
    return [
      for (final r in rows)
        {
          'id': r.id,
          'trackId': r.trackId,
          'playedAt': r.playedAt,
          'listenedMs': r.listenedMs,
          'validPlay': r.validPlay,
          'completed': r.completed,
        },
    ];
  }

  /// 插件记录导出：整条 `PluginRecord.toJson()` 数组。
  Future<List<Map<String, dynamic>>> exportPlugins() async {
    final rows = await (_db.select(
      _db.plugins,
    )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
    return [for (final row in rows) ?_decodeMap(row.payload)];
  }

  /// 播放快照导出。
  Future<Map<String, dynamic>?> exportPlayback() async {
    final snapshot = await loadPlaybackSnapshot(database: _db);
    return snapshot?.toJson();
  }

  // ---- 导入（全量替换） ----

  /// 媒体库全量恢复：清空 `tracks` 及其来源/档位/匹配键，再按备份数字 id
  /// 原样写回。
  ///
  /// 同时清空依赖媒体库的下游表（收藏、播放记录）——调用方需在恢复完
  /// 媒体库后再恢复勾选的下游数据。
  Future<void> importLibrary(Map<String, dynamic> payload) async {
    final rawTracks = payload['tracks'];
    final rawSources = payload['sources'];
    final rawVariants = payload['variants'];
    if (rawTracks is! List || rawSources is! List || rawVariants is! List) {
      throw const FormatException('媒体库备份结构不正确');
    }
    await _db.transaction(() async {
      // 先删下游（外键开启后会被级联，这里显式清一遍保持确定性）。
      await _db.delete(_db.favorites).go();
      await _db.delete(_db.playHistory).go();
      await _db.delete(_db.trackVariants).go();
      await _db.delete(_db.trackSources).go();
      await _db.delete(_db.trackSearchKeys).go();
      await _db.delete(_db.tracks).go();

      for (final item in rawTracks) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final id = (map['id'] as num?)?.toInt();
        if (id == null || id <= 0) continue;
        final artists = map['artists'];
        await _db
            .into(_db.tracks)
            .insert(
              TracksCompanion.insert(
                id: Value(id),
                title: '${map['title'] ?? ''}',
                artists: jsonEncode(artists is List ? artists : const []),
                album: Value('${map['album'] ?? ''}'),
                artwork: Value('${map['artwork'] ?? ''}'),
                genre: Value('${map['genre'] ?? ''}'),
                releaseDate: Value('${map['releaseDate'] ?? ''}'),
                durationMs: Value((map['durationMs'] as num?)?.toInt()),
                createdAt: (map['createdAt'] as num?)?.toInt() ?? 0,
                updatedAt: (map['updatedAt'] as num?)?.toInt() ?? 0,
              ),
            );
      }
      for (final item in rawSources) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final id = (map['id'] as num?)?.toInt();
        final trackId = (map['trackId'] as num?)?.toInt();
        if (id == null || trackId == null) continue;
        await _db
            .into(_db.trackSources)
            .insert(
              TrackSourcesCompanion.insert(
                id: Value(id),
                trackId: trackId,
                pluginId: '${map['pluginId'] ?? ''}',
                sourceKey: Value(map['sourceKey'] as String?),
                sourceId: '${map['sourceId'] ?? ''}',
                rawPayload: Value('${map['raw'] ?? '{}'}'),
                matchKind: Value('${map['matchKind'] ?? 'exact'}'),
                matchScore: Value((map['matchScore'] as num?)?.toDouble()),
                priority: Value((map['priority'] as num?)?.toInt() ?? 0),
                createdAt: (map['createdAt'] as num?)?.toInt() ?? 0,
              ),
            );
      }
      // 旧备份可能带重复档位（当时没有唯一约束）：跳过重复行，
      // 否则一条脏数据会让整个媒体库恢复失败。
      final seenVariants = <String>{};
      for (final item in rawVariants) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final id = (map['id'] as num?)?.toInt();
        final sourcePk = (map['sourcePk'] as num?)?.toInt();
        if (id == null || sourcePk == null) continue;
        final qualityKey = '${map['qualityKey'] ?? ''}';
        if (!seenVariants.add('$sourcePk|$qualityKey')) continue;
        await _db
            .into(_db.trackVariants)
            .insert(
              TrackVariantsCompanion.insert(
                id: Value(id),
                sourcePk: sourcePk,
                qualityKey: qualityKey,
                bitrate: Value((map['bitrate'] as num?)?.toInt()),
                sampleRate: Value((map['sampleRate'] as num?)?.toInt()),
                bitDepth: Value((map['bitDepth'] as num?)?.toInt()),
                format: Value(map['format'] as String?),
                available: Value(map['available'] != false),
              ),
            );
      }
      // 重建派生匹配键：它不随备份导出，缺了会让恢复后的规则/打分合并
      // 找不到任何候选（只剩精确匹配）。与入库时用的归一化逻辑保持一致。
      final trackRows = await _db.select(_db.tracks).get();
      for (final row in trackRows) {
        final artistsRaw = jsonDecode(row.artists);
        final keys = computeMatchKeys(
          title: row.title,
          artists: artistsRaw is List
              ? artistsRaw.map((e) => '$e').toList()
              : const <String>[],
        );
        await _db
            .into(_db.trackSearchKeys)
            .insertOnConflictUpdate(
              TrackSearchKeysCompanion.insert(
                trackId: Value(row.id),
                titleKey: keys.titleKey,
                artistKey: keys.artistKey,
                titleFirstChar: keys.titleFirstChar,
                durationMs: Value(row.durationMs),
                versionTag: Value(keys.versionTag),
              ),
            );
      }
    });
  }

  /// 收藏全量恢复。
  Future<void> importFavorites(List<dynamic> entries) async {
    await _db.transaction(() async {
      await _db.delete(_db.favorites).go();
      var position = 0;
      for (final item in entries) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final trackId = (map['trackId'] as num?)?.toInt();
        if (trackId == null || trackId <= 0) continue;
        await _db
            .into(_db.favorites)
            .insert(
              FavoritesCompanion.insert(
                trackId: Value(trackId),
                position: (map['position'] as num?)?.toInt() ?? position,
                createdAt: (map['createdAt'] as num?)?.toInt() ?? 0,
              ),
            );
        position++;
      }
    });
  }

  /// 播放记录全量恢复。
  Future<void> importHistory(List<dynamic> entries) async {
    await _db.transaction(() async {
      await _db.delete(_db.playHistory).go();
      for (final item in entries) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final trackId = (map['trackId'] as num?)?.toInt();
        final playedAt = (map['playedAt'] as num?)?.toInt();
        if (trackId == null || trackId <= 0 || playedAt == null) continue;
        await _db
            .into(_db.playHistory)
            .insert(
              PlayHistoryCompanion.insert(
                trackId: trackId,
                playedAt: playedAt,
                listenedMs: Value((map['listenedMs'] as num?)?.toInt() ?? 0),
                validPlay: Value(map['validPlay'] == true),
                completed: Value(map['completed'] == true),
              ),
            );
      }
    });
  }

  /// 覆盖插件记录。
  Future<void> importPlugins(List<dynamic> entries) async {
    await _db.transaction(() async {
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
    });
  }

  /// 覆盖播放快照。
  Future<void> importPlayback(Map<String, dynamic> payload) async {
    final snapshot = PlaybackSnapshot.fromJson(payload);
    if (snapshot == null) return;
    await savePlaybackSnapshot(snapshot, database: _db);
    await _db
        .into(_db.snapshots)
        .insertOnConflictUpdate(
          SnapshotsCompanion.insert(
            kind: 'playback',
            payload: jsonEncode(payload),
          ),
        );
  }

  // ---- 清空（未勾选的范围） ----

  /// 清空某个范围对应的本地数据。未勾选的范围在恢复时要清空。
  Future<void> clearSection(String sectionKey) async {
    switch (sectionKey) {
      case 'library':
        await _db.transaction(() async {
          await _db.delete(_db.favorites).go();
          await _db.delete(_db.playHistory).go();
          await _db.delete(_db.trackVariants).go();
          await _db.delete(_db.trackSources).go();
          await _db.delete(_db.trackSearchKeys).go();
          await _db.delete(_db.tracks).go();
        });
      case 'favorites':
        await _db.delete(_db.favorites).go();
      case 'history':
        await _db.delete(_db.playHistory).go();
      case 'plugins':
        await _db.delete(_db.plugins).go();
      case 'playback':
        await clearPlaybackSnapshot(database: _db);
        await (_db.delete(
          _db.snapshots,
        )..where((s) => s.kind.equals('playback'))).go();
    }
  }

  // ---- 快照（恢复前的回滚点） ----

  /// 把当前库内各 section 导出成一份 JSON，作为恢复失败时的回滚点。
  Future<Map<String, dynamic>> snapshot() async => {
    'library': await exportLibrary(),
    'favorites': await exportFavorites(),
    'history': await exportHistory(),
    'plugins': await exportPlugins(),
    'playback': await exportPlayback(),
  };

  /// 用快照覆盖回库（尽力而为，逐项 try）。
  Future<void> restoreSnapshot(
    Map<String, dynamic> snapshot, {
    Set<String>? only,
  }) async {
    bool wanted(String key) => only == null || only.contains(key);

    final library = snapshot['library'];
    if (wanted('library') && library is Map) {
      await _tryRestore(
        () => importLibrary(Map<String, dynamic>.from(library)),
      );
    }
    final favorites = snapshot['favorites'];
    if (wanted('favorites') && favorites is List) {
      await _tryRestore(() => importFavorites(favorites));
    }
    final history = snapshot['history'];
    if (wanted('history') && history is List) {
      await _tryRestore(() => importHistory(history));
    }
    final plugins = snapshot['plugins'];
    if (wanted('plugins') && plugins is List) {
      await _tryRestore(() => importPlugins(plugins));
    }
    final playback = snapshot['playback'];
    if (wanted('playback') && playback is Map) {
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
