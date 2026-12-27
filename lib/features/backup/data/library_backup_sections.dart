import 'dart:convert';

import 'package:drift/drift.dart';

import '../../filesource/data/file_source_config.dart';
import '../../library/data/database.dart';
import '../../library/data/track_library_repository.dart';
import '../../library/domain/matcher.dart';
import '../../playback/data/playback_store.dart';
import '../../plugins/compat/track_adapter.dart';

/// 备份用的「section ↔ SQLite」双向转换。
///
/// 备份恢复是**全量语义**：
/// - 勾选的范围导出全部数据，保留媒体库数字 id；
/// - 恢复时先清空该范围对应表，再按备份里的数字 id 原样写回；
/// - 不按 identity 匹配、不合并、不做增量；
/// - 未勾选的范围由调用方清空本地数据（见 `BackupRepository.import`）。
///
/// 备份格式 5 的 `library.json` 形状（`version: 2`）：
/// 顶层键与 schema v7 的表一一对应——`plugins`（过滤占位行的插件记录）、
/// `file_sources`（`credentialRef` 恒为 null，`configJson` 保留）、`tracks`、
/// `artists`、`albums`、`genres`、`track_artists`、`track_genres`、`artworks`、
/// `track_sources`（插件/文件两类来源，文件来源额外带 `filePath`，不导出
/// `fileId`）、`track_variants`、`lyrics`、`track_user_state`、`play_history`、
/// `playlists`、`playlist_items`、`playback_queue_items`、`playback_cursors`、
/// `meta`。行内字段用 camelCase，对应各表列名。
///
/// `files`（扫描缓存）不进备份：恢复时保留本地扫描缓存，再把
/// `track_sources.file_id` 置空并调用 [relinkFileSourceRows] 按
/// `(file_source_id, path)` 重连；无法重连的行在 `meta` 里记录
/// `file_sources_pending_relink = '1'`，等文件源重扫后再次重连。
class LibraryBackupSections {
  LibraryBackupSections(this._db);

  final LibraryDatabase _db;

  /// `meta` 中表示仍有文件来源待重连的标记键。
  static const String pendingRelinkMetaKey = 'file_sources_pending_relink';

  // ---- 导出 ----

  /// 媒体库全量导出（format 5，`version: 2`）。
  ///
  /// 保留原始数字 id：下游表（收藏、播放记录、播放队列）的 `track_id`
  /// 直接引用这些 id，恢复时原样写回即可完整还原。
  Future<Map<String, dynamic>> exportLibrary() async {
    final tracks = await (_db.select(
      _db.tracks,
    )..orderBy([(t) => OrderingTerm.asc(t.id)])).get();
    final artists = await (_db.select(
      _db.artists,
    )..orderBy([(a) => OrderingTerm.asc(a.id)])).get();
    final albums = await (_db.select(
      _db.albums,
    )..orderBy([(a) => OrderingTerm.asc(a.id)])).get();
    final genres = await (_db.select(
      _db.genres,
    )..orderBy([(g) => OrderingTerm.asc(g.id)])).get();
    final artworks = await (_db.select(
      _db.artworks,
    )..orderBy([(a) => OrderingTerm.asc(a.id)])).get();
    final trackArtists =
        await (_db.select(_db.trackArtists)..orderBy([
              (a) => OrderingTerm.asc(a.trackId),
              (a) => OrderingTerm.asc(a.position),
              (a) => OrderingTerm.asc(a.artistId),
            ]))
            .get();
    final trackGenres =
        await (_db.select(_db.trackGenres)..orderBy([
              (g) => OrderingTerm.asc(g.trackId),
              (g) => OrderingTerm.asc(g.genreId),
            ]))
            .get();
    final fileSources = await (_db.select(
      _db.fileSources,
    )..orderBy([(s) => OrderingTerm.asc(s.id)])).get();
    final filePaths = {
      for (final f in await _db.select(_db.files).get()) f.id: f.path,
    };
    final sources = await (_db.select(
      _db.trackSources,
    )..orderBy([(s) => OrderingTerm.asc(s.id)])).get();
    final variants = await (_db.select(
      _db.trackVariants,
    )..orderBy([(v) => OrderingTerm.asc(v.id)])).get();
    final lyrics = await (_db.select(
      _db.lyrics,
    )..orderBy([(l) => OrderingTerm.asc(l.id)])).get();
    final userStates = await (_db.select(
      _db.trackUserState,
    )..orderBy([(s) => OrderingTerm.asc(s.trackId)])).get();
    final history = await (_db.select(
      _db.playHistory,
    )..orderBy([(h) => OrderingTerm.asc(h.id)])).get();
    final playlists = await (_db.select(
      _db.playlists,
    )..orderBy([(p) => OrderingTerm.asc(p.id)])).get();
    final playlistItems =
        await (_db.select(_db.playlistItems)..orderBy([
              (i) => OrderingTerm.asc(i.playlistId),
              (i) => OrderingTerm.asc(i.position),
            ]))
            .get();
    final queueItems = await (_db.select(
      _db.playbackQueueItems,
    )..orderBy([(q) => OrderingTerm.asc(q.position)])).get();
    final cursors = await (_db.select(
      _db.playbackCursors,
    )..orderBy([(c) => OrderingTerm.asc(c.id)])).get();
    final meta = await (_db.select(
      _db.meta,
    )..orderBy([(m) => OrderingTerm.asc(m.key)])).get();

    return {
      'version': 2,
      'plugins': await exportPlugins(),
      'file_sources': [
        for (final f in fileSources)
          {
            'id': f.id,
            'uid': f.uid,
            'kind': f.kind,
            'name': f.name,
            'rootPath': f.rootPath,
            'configJson': FileSourceConfig.stripSensitive(f.configJson),
            // 凭据不放备份：钥匙串引用留在原设备，恢复后为空。
            'credentialRef': null,
            'enabled': f.enabled,
            'priority': f.priority,
            'lastScanAt': f.lastScanAt,
            'createdAt': f.createdAt,
            'updatedAt': f.updatedAt,
          },
      ],
      'tracks': [
        for (final t in tracks)
          {
            'id': t.id,
            'uid': t.uid,
            'title': t.title,
            'sortTitle': t.sortTitle,
            'titleSortKey': t.titleSortKey,
            'albumId': t.albumId,
            'trackNo': t.trackNo,
            'discNo': t.discNo,
            'year': t.year,
            'durationMs': t.durationMs,
            'composer': t.composer,
            'lyricist': t.lyricist,
            'artworkId': t.artworkId,
            'createdAt': t.createdAt,
            'updatedAt': t.updatedAt,
          },
      ],
      'artists': [
        for (final a in artists)
          {
            'id': a.id,
            'uid': a.uid,
            'name': a.name,
            'sortName': a.sortName,
            'nameNorm': a.nameNorm,
            'artworkId': a.artworkId,
            'createdAt': a.createdAt,
            'updatedAt': a.updatedAt,
          },
      ],
      'albums': [
        for (final a in albums)
          {
            'id': a.id,
            'uid': a.uid,
            'title': a.title,
            'titleNorm': a.titleNorm,
            'artistNorm': a.artistNorm,
            'year': a.year,
            'artworkId': a.artworkId,
            'createdAt': a.createdAt,
            'updatedAt': a.updatedAt,
          },
      ],
      'genres': [
        for (final g in genres) {'id': g.id, 'name': g.name},
      ],
      'track_artists': [
        for (final a in trackArtists)
          {
            'trackId': a.trackId,
            'artistId': a.artistId,
            'role': a.role,
            'position': a.position,
          },
      ],
      'track_genres': [
        for (final g in trackGenres)
          {'trackId': g.trackId, 'genreId': g.genreId},
      ],
      'artworks': [
        for (final a in artworks)
          {
            'id': a.id,
            'hash': a.hash,
            'source': a.source,
            'url': a.url,
            'width': a.width,
            'height': a.height,
            'palette': a.palette,
            'cachePath': a.cachePath,
            'createdAt': a.createdAt,
          },
      ],
      'track_sources': [
        for (final s in sources)
          {
            'id': s.id,
            'trackId': s.trackId,
            'originKind': s.originKind,
            'pluginId': s.pluginId,
            'fileSourceId': s.fileSourceId,
            'externalId': s.externalId,
            'sourceKey': s.sourceKey,
            'originKey': s.originKey,
            'startMs': s.startMs,
            'endMs': s.endMs,
            'cuePath': s.cuePath,
            'qualityScore': s.qualityScore,
            'priority': s.priority,
            'payloadJson': s.payloadJson,
            'addedAt': s.addedAt,
            'lastSeenAt': s.lastSeenAt,
            // 文件来源导出可读路径，恢复时用来按 path 重连；不导出 fileId。
            if (s.originKind == 'file')
              'filePath': s.fileId == null
                  ? _filePathFromOriginKey(s.originKey)
                  : filePaths[s.fileId] ?? _filePathFromOriginKey(s.originKey),
          },
      ],
      'track_variants': [
        for (final v in variants)
          {
            'id': v.id,
            'sourceId': v.sourceId,
            'qualityKey': v.qualityKey,
            'bitrate': v.bitrate,
            'sampleRate': v.sampleRate,
            'bitDepth': v.bitDepth,
            'format': v.format,
            'available': v.available,
          },
      ],
      'lyrics': [
        for (final l in lyrics)
          {
            'id': l.id,
            'trackId': l.trackId,
            'format': l.format,
            'content': l.content,
            'contentHash': l.contentHash,
            'source': l.source,
            'offsetMs': l.offsetMs,
            'confidence': l.confidence,
            'isActive': l.isActive,
            'createdAt': l.createdAt,
          },
      ],
      'track_user_state': [
        for (final s in userStates)
          {
            'trackId': s.trackId,
            'loved': s.loved,
            'favoritePosition': s.favoritePosition,
            'rating': s.rating,
            'playCount': s.playCount,
            'lastPlayedAt': s.lastPlayedAt,
            'createdAt': s.createdAt,
            'updatedAt': s.updatedAt,
          },
      ],
      'play_history': [
        for (final h in history)
          {
            'id': h.id,
            'trackId': h.trackId,
            'deviceId': h.deviceId,
            'playedAt': h.playedAt,
            'listenedMs': h.listenedMs,
            'validPlay': h.validPlay,
            'completed': h.completed,
            'scrobbled': h.scrobbled,
          },
      ],
      'playlists': [
        for (final p in playlists)
          {
            'id': p.id,
            'uid': p.uid,
            'name': p.name,
            'kind': p.kind,
            'rulesJson': p.rulesJson,
            'deleted': p.deleted,
            'createdAt': p.createdAt,
            'updatedAt': p.updatedAt,
          },
      ],
      'playlist_items': [
        for (final i in playlistItems)
          {
            'playlistId': i.playlistId,
            'position': i.position,
            'trackId': i.trackId,
            'addedAt': i.addedAt,
          },
      ],
      'playback_queue_items': [
        for (final q in queueItems)
          {
            'position': q.position,
            'trackId': q.trackId,
            'trackJson': q.trackJson,
          },
      ],
      'playback_cursors': [
        for (final c in cursors)
          {
            'id': c.id,
            'queueIndex': c.queueIndex,
            'positionMs': c.positionMs,
            'durationMs': c.durationMs,
            'mode': c.mode,
          },
      ],
      'meta': [
        for (final m in meta) {'key': m.key, 'value': m.value},
      ],
    };
  }

  /// 收藏全量导出：曲目收藏（`track_user_state.loved`）+ 集合条目收藏。
  Future<List<Map<String, dynamic>>> exportFavorites() async {
    final rows = await (_db.select(
      _db.trackUserState,
    )..where((s) => s.loved.equals(true))).get();
    rows.sort((a, b) {
      final pa = a.favoritePosition ?? 1 << 30;
      final pb = b.favoritePosition ?? 1 << 30;
      final byPos = pa.compareTo(pb);
      return byPos != 0 ? byPos : a.trackId.compareTo(b.trackId);
    });
    final collectionRows =
        await (_db.select(_db.collectionFavorites)..orderBy([
              (r) => OrderingTerm.asc(r.createdAt),
              (r) => OrderingTerm.asc(r.id),
            ]))
            .get();
    return [
      for (final r in rows)
        {
          'trackId': r.trackId,
          'position': r.favoritePosition ?? 0,
          'createdAt': r.createdAt,
        },
      for (final r in collectionRows)
        {
          'collectionId': r.id,
          'kind': r.kind,
          'title': r.title,
          'cover': r.cover,
          'refJson': r.refJson,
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

  /// 插件记录导出：整条 `PluginRecord.toJson()` 数组（过滤占位行）。
  Future<List<Map<String, dynamic>>> exportPlugins() async {
    final rows = await (_db.select(
      _db.plugins,
    )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
    final result = <Map<String, dynamic>>[];
    for (final row in rows) {
      final map = _decodeMap(row.payload);
      if (!isPlaceholderPluginPayload(map)) result.add(map);
    }
    return result;
  }

  /// 播放快照导出。
  Future<Map<String, dynamic>?> exportPlayback() async {
    final snapshot = await loadPlaybackSnapshot(database: _db);
    return snapshot?.toJson();
  }

  // ---- 导入（全量替换） ----

  /// 媒体库全量恢复（format 5）：清空相关表，再按备份数字 id 原样写回。
  ///
  /// 同时清空依赖媒体库的下游表（歌词、收藏状态、播放记录、歌单、队列等）
  /// ——调用方需在恢复完媒体库后再恢复勾选的下游 section（收藏 / 历史 /
  /// 播放快照）。
  ///
  /// `files` 表不在备份里：清空 `file_sources` 前会暂存本地扫描缓存，恢复
  /// `file_sources` 后把仍匹配的缓存行写回；导入 `track_sources` 时
  /// `file_id` 置 null，最后调用 [relinkFileSourceRows] 按 path 重连。
  Future<void> importLibrary(Map<String, dynamic> payload) async {
    final rawTracks = payload['tracks'];
    final rawSources = payload['track_sources'];
    final rawVariants = payload['track_variants'];
    if (rawTracks is! List || rawSources is! List || rawVariants is! List) {
      throw const FormatException('媒体库备份结构不正确');
    }
    await _db.transaction(() async {
      // 队列项引用 `tracks(id)` 且带 `ON DELETE SET NULL` + 双列 CHECK：
      // 直接删曲目会因 `track_id` 被置空而同为 `track_json` 空触发 CHECK。
      // 删除前先把已入库队列项转存成 `track_json`，保证队列上下文不丢。
      await _detachQueueFromLibrary();

      // files 不进备份：删 file_sources 会级联清掉 files，先留一份本地
      // 扫描缓存，等 file_sources 按备份 id 写回后把匹配的来源筛回来。
      final preservedFiles = await _db.select(_db.files).get();

      final rawQueue = payload['playback_queue_items'];
      final rawCursors = payload['playback_cursors'];
      final hasQueuePayload = rawQueue is List;
      final hasCursorsPayload = rawCursors is List || rawCursors is Map;
      if (hasQueuePayload) {
        await _db.delete(_db.playbackQueueItems).go();
      }
      if (hasCursorsPayload) {
        await _db.delete(_db.playbackCursors).go();
      }

      // 先删下游（外键开启后会被级联，这里显式清一遍保持确定性）。
      await _db.delete(_db.trackVariants).go();
      await _db.delete(_db.trackSources).go();
      await _db.delete(_db.lyrics).go();
      await _db.delete(_db.trackUserState).go();
      await _db.delete(_db.playHistory).go();
      await _db.delete(_db.playlistItems).go();
      await _db.delete(_db.playlists).go();
      await _db.delete(_db.collectionFavorites).go();
      await _db.delete(_db.trackSearchKeys).go();
      await _db.delete(_db.trackArtists).go();
      await _db.delete(_db.trackGenres).go();
      await _db.delete(_db.tracks).go();
      await _db.delete(_db.albums).go();
      await _db.delete(_db.artists).go();
      await _db.delete(_db.genres).go();
      await _db.delete(_db.artworks).go();
      await _db.delete(_db.fileSources).go();

      final now = DateTime.now().millisecondsSinceEpoch;

      // 插件记录随媒体库一起恢复（过滤占位行仅影响导出，恢复走同一套
      // 按 id diff 的逻辑，保留本地占位插件行作为来源外键锚点）。
      final rawPlugins = payload['plugins'];
      if (rawPlugins is List) {
        await _importPluginsInTransaction(rawPlugins);
      }

      // 实体表：恢复原始数字 id；对缺失的可选外键容错置空。
      final artworkIds = <int>{};
      for (final map in _mapList(payload['artworks'])) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        await _db.customStatement(
          'INSERT INTO artworks(id, hash, source, url, width, height, '
          'palette, cache_path, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(map['hash'], newUid('artwork:$id')),
            _asString(map['source'], 'remote'),
            _asString(map['url']),
            _asInt(map['width']),
            _asInt(map['height']),
            _asStringOrNull(map['palette']),
            _asString(map['cachePath']),
            _asInt(map['createdAt']) ?? 0,
          ],
        );
        artworkIds.add(id);
      }

      final albumIds = <int>{};
      for (final map in _mapList(payload['albums'])) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        final title = _asString(map['title']);
        final artworkId = _asInt(map['artworkId']);
        await _db.customStatement(
          'INSERT INTO albums(id, uid, title, title_norm, artist_norm, year, '
          'artwork_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(map['uid'], newUid('album:$id')),
            title,
            _asString(map['titleNorm'], nameNormOf(title)),
            _asString(map['artistNorm']),
            _asInt(map['year']),
            artworkId != null && artworkIds.contains(artworkId)
                ? artworkId
                : null,
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
        albumIds.add(id);
      }

      final artistIds = <int>{};
      for (final map in _mapList(payload['artists'])) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        final name = _asString(map['name']);
        final artworkId = _asInt(map['artworkId']);
        await _db.customStatement(
          'INSERT INTO artists(id, uid, name, sort_name, name_norm, '
          'artwork_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(map['uid'], newUid('artist:$id')),
            name,
            _asStringOrNull(map['sortName']) ?? name,
            _asString(map['nameNorm'], nameNormOf(name)),
            artworkId != null && artworkIds.contains(artworkId)
                ? artworkId
                : null,
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
        artistIds.add(id);
      }

      final genreIds = <int>{};
      for (final map in _mapList(payload['genres'])) {
        final id = _asInt(map['id']);
        final name = _asString(map['name']);
        if (id == null || id <= 0 || name.isEmpty) continue;
        await _db.customStatement(
          'INSERT INTO genres(id, name) VALUES (?, ?)',
          [id, name],
        );
        genreIds.add(id);
      }

      final trackIds = <int>{};
      for (final map in _mapList(rawTracks)) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        final title = _asString(map['title']);
        final albumId = _asInt(map['albumId']);
        final artworkId = _asInt(map['artworkId']);
        await _db.customStatement(
          'INSERT INTO tracks(id, uid, title, sort_title, title_sort_key, '
          'album_id, track_no, disc_no, year, duration_ms, composer, lyricist, '
          'artwork_id, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(
              map['uid'],
              newUid('track:$id:$title:${_asString(map['artists'])}'),
            ),
            title,
            _asStringOrNull(map['sortTitle']) ?? title,
            _asString(map['titleSortKey'], nameNormOf(title)),
            albumId != null && albumIds.contains(albumId) ? albumId : null,
            _asInt(map['trackNo']),
            _asInt(map['discNo']),
            _asInt(map['year']),
            _asInt(map['durationMs']) ?? 0,
            _asStringOrNull(map['composer']),
            _asStringOrNull(map['lyricist']),
            artworkId != null && artworkIds.contains(artworkId)
                ? artworkId
                : null,
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
        trackIds.add(id);
      }

      for (final map in _mapList(payload['track_artists'])) {
        final trackId = _asInt(map['trackId']);
        final artistId = _asInt(map['artistId']);
        if (trackId == null ||
            artistId == null ||
            !trackIds.contains(trackId) ||
            !artistIds.contains(artistId)) {
          continue;
        }
        await _db.customStatement(
          'INSERT OR IGNORE INTO track_artists(track_id, artist_id, role, '
          'position) VALUES (?, ?, ?, ?)',
          [
            trackId,
            artistId,
            _asString(map['role'], 'main'),
            _asInt(map['position']) ?? 0,
          ],
        );
      }

      for (final map in _mapList(payload['track_genres'])) {
        final trackId = _asInt(map['trackId']);
        final genreId = _asInt(map['genreId']);
        if (trackId == null ||
            genreId == null ||
            !trackIds.contains(trackId) ||
            !genreIds.contains(genreId)) {
          continue;
        }
        await _db.customStatement(
          'INSERT OR IGNORE INTO track_genres(track_id, genre_id) '
          'VALUES (?, ?)',
          [trackId, genreId],
        );
      }

      // 文件源配置：credentialRef 一律置空（导出本身就是 null），
      // configJson（非敏感配置）保留。
      final fileSourceIds = <int>{};
      for (final map in _mapList(payload['file_sources'])) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        await _db.customStatement(
          'INSERT INTO file_sources(id, uid, kind, name, root_path, '
          'config_json, credential_ref, enabled, priority, last_scan_at, '
          'created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(map['uid'], newUid('file-source:$id')),
            _asString(map['kind'], 'local'),
            _asString(map['name']),
            _asString(map['rootPath']),
            FileSourceConfig.stripSensitive(_asString(map['configJson'], '{}')),
            _asBool(map['enabled'], fallback: true) ? 1 : 0,
            _asInt(map['priority']) ?? 0,
            _asInt(map['lastScanAt']),
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
        fileSourceIds.add(id);
      }

      // 写回仍有效的本地扫描缓存（files 不进备份，但同机恢复可复用）。
      for (final f in preservedFiles) {
        if (!fileSourceIds.contains(f.sourceId)) continue;
        await _db.customStatement(
          'INSERT OR IGNORE INTO files(source_id, path, size, mtime_ms, '
          'tag_hash, scan_state, scan_error, audio_json, fingerprint, '
          'last_seen_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            f.sourceId,
            f.path,
            f.size,
            f.mtimeMs,
            f.tagHash,
            f.scanState,
            f.scanError,
            f.audioJson,
            f.fingerprint,
            f.lastSeenAt,
          ],
        );
      }

      // 来源：fileId 一律置 null，等 relink 按 path 回填；插件来源缺失
      // 插件时补占位行，避免外键失败。
      final sourceIds = <int>{};
      for (final map in _mapList(rawSources)) {
        final id = _asInt(map['id']);
        final trackId = _asInt(map['trackId']);
        if (id == null ||
            id <= 0 ||
            trackId == null ||
            !trackIds.contains(trackId)) {
          continue;
        }
        final originKind = _asString(map['originKind'], 'plugin');
        final rawPluginId = _asStringOrNull(map['pluginId']);
        final pluginId = rawPluginId == null || rawPluginId.isEmpty
            ? null
            : rawPluginId;
        if (pluginId != null) {
          await _ensurePluginRow(pluginId, now);
        }
        final rawFileSourceId = _asInt(map['fileSourceId']);
        final fileSourceId =
            rawFileSourceId != null && fileSourceIds.contains(rawFileSourceId)
            ? rawFileSourceId
            : null;
        final externalId = _asStringOrNull(map['externalId']);
        final sourceKey = _asStringOrNull(map['sourceKey']);
        var originKey = _asString(map['originKey']);
        if (originKey.isEmpty) {
          if (originKind == 'file') {
            originKey = 'file:${_asString(map['filePath'])}';
          } else if (sourceKey != null && sourceKey.isNotEmpty) {
            originKey = '$sourceKey:${externalId ?? ''}';
          } else {
            originKey = '${pluginId ?? ''}:${externalId ?? ''}';
          }
        }
        final rawPayload = map['payloadJson'];
        final payloadJson = rawPayload is String
            ? rawPayload
            : rawPayload == null
            ? '{}'
            : jsonEncode(rawPayload);
        await _db.customStatement(
          'INSERT INTO track_sources(id, track_id, origin_kind, plugin_id, '
          'file_source_id, file_id, external_id, source_key, origin_key, '
          'start_ms, end_ms, cue_path, quality_score, priority, payload_json, '
          'added_at, last_seen_at) '
          'VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            trackId,
            originKind,
            pluginId,
            fileSourceId,
            externalId,
            sourceKey,
            originKey,
            _asInt(map['startMs']) ?? 0,
            _asInt(map['endMs']),
            _asStringOrNull(map['cuePath']),
            _asInt(map['qualityScore']) ?? 0,
            _asInt(map['priority']) ?? 0,
            payloadJson,
            _asInt(map['addedAt']) ?? 0,
            _asInt(map['lastSeenAt']),
          ],
        );
        sourceIds.add(id);
      }

      // 档位（旧备份可能带重复，跳过重复行避免一条脏数据毁掉整库恢复）。
      final seenVariants = <String>{};
      for (final map in _mapList(rawVariants)) {
        final id = _asInt(map['id']);
        final sourceId = _asInt(map['sourceId']);
        if (id == null ||
            id <= 0 ||
            sourceId == null ||
            !sourceIds.contains(sourceId)) {
          continue;
        }
        final qualityKey = _asString(map['qualityKey']);
        if (!seenVariants.add('$sourceId|$qualityKey')) continue;
        await _db.customStatement(
          'INSERT INTO track_variants(id, source_id, quality_key, bitrate, '
          'sample_rate, bit_depth, format, available) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            sourceId,
            qualityKey,
            _asInt(map['bitrate']),
            _asInt(map['sampleRate']),
            _asInt(map['bitDepth']),
            _asStringOrNull(map['format']),
            _asBool(map['available'], fallback: true) ? 1 : 0,
          ],
        );
      }

      for (final map in _mapList(payload['lyrics'])) {
        final id = _asInt(map['id']);
        final trackId = _asInt(map['trackId']);
        if (id == null ||
            id <= 0 ||
            trackId == null ||
            !trackIds.contains(trackId)) {
          continue;
        }
        await _db.customStatement(
          'INSERT OR IGNORE INTO lyrics(id, track_id, format, content, '
          'content_hash, source, offset_ms, confidence, is_active, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            trackId,
            _asString(map['format']),
            _asString(map['content']),
            _asString(map['contentHash']),
            _asString(map['source']),
            _asInt(map['offsetMs']) ?? 0,
            _asDouble(map['confidence'], 1.0),
            _asBool(map['isActive'], fallback: true) ? 1 : 0,
            _asInt(map['createdAt']) ?? now,
          ],
        );
      }

      for (final map in _mapList(payload['track_user_state'])) {
        final trackId = _asInt(map['trackId']);
        if (trackId == null || !trackIds.contains(trackId)) continue;
        await _db.customStatement(
          'INSERT OR REPLACE INTO track_user_state(track_id, loved, '
          'favorite_position, rating, play_count, last_played_at, created_at, '
          'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            trackId,
            _asBool(map['loved']) ? 1 : 0,
            _asInt(map['favoritePosition']),
            _asInt(map['rating']),
            _asInt(map['playCount']) ?? 0,
            _asInt(map['lastPlayedAt']),
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
      }

      for (final map in _mapList(payload['play_history'])) {
        final id = _asInt(map['id']);
        final trackId = _asInt(map['trackId']);
        if (id == null ||
            id <= 0 ||
            trackId == null ||
            !trackIds.contains(trackId)) {
          continue;
        }
        await _db.customStatement(
          'INSERT INTO play_history(id, track_id, device_id, played_at, '
          'listened_ms, valid_play, completed, scrobbled) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            trackId,
            _asStringOrNull(map['deviceId']),
            _asInt(map['playedAt']) ?? 0,
            _asInt(map['listenedMs']) ?? 0,
            _asBool(map['validPlay']) ? 1 : 0,
            _asBool(map['completed']) ? 1 : 0,
            _asBool(map['scrobbled']) ? 1 : 0,
          ],
        );
      }

      final playlistIds = <int>{};
      for (final map in _mapList(payload['playlists'])) {
        final id = _asInt(map['id']);
        if (id == null || id <= 0) continue;
        final name = _asString(map['name']);
        await _db.customStatement(
          'INSERT INTO playlists(id, uid, name, kind, rules_json, deleted, '
          'created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            _asString(map['uid'], newUid('playlist:$id:$name')),
            name,
            _asString(map['kind'], 'static'),
            _asStringOrNull(map['rulesJson']),
            _asBool(map['deleted']) ? 1 : 0,
            _asInt(map['createdAt']) ?? now,
            _asInt(map['updatedAt']) ?? now,
          ],
        );
        playlistIds.add(id);
      }

      for (final map in _mapList(payload['playlist_items'])) {
        final playlistId = _asInt(map['playlistId']);
        final position = _asInt(map['position']);
        final trackId = _asInt(map['trackId']);
        if (playlistId == null ||
            position == null ||
            trackId == null ||
            !playlistIds.contains(playlistId) ||
            !trackIds.contains(trackId)) {
          continue;
        }
        await _db.customStatement(
          'INSERT OR IGNORE INTO playlist_items(playlist_id, position, '
          'track_id, added_at) VALUES (?, ?, ?, ?)',
          [playlistId, position, trackId, _asInt(map['addedAt']) ?? now],
        );
      }

      if (hasQueuePayload) {
        final seenPositions = <int>{};
        for (final map in _mapList(rawQueue)) {
          final position = _asInt(map['position']);
          if (position == null || position < 0) continue;
          if (!seenPositions.add(position)) continue;
          var trackId = _asInt(map['trackId']);
          if (trackId != null && !trackIds.contains(trackId)) trackId = null;
          final rawTrackJson = map['trackJson'];
          final trackJson = rawTrackJson is String
              ? rawTrackJson
              : rawTrackJson == null
              ? null
              : jsonEncode(rawTrackJson);
          if (trackId == null &&
              (trackJson == null || trackJson.trim().isEmpty)) {
            continue;
          }
          await _db.customStatement(
            'INSERT INTO playback_queue_items(position, track_id, track_json) '
            'VALUES (?, ?, ?)',
            [position, trackId, trackJson],
          );
        }
      }

      if (hasCursorsPayload) {
        final cursorMaps = rawCursors is List
            ? _mapList(rawCursors)
            : _mapList([rawCursors]);
        for (final map in cursorMaps) {
          final id = _asInt(map['id']) ?? 1;
          if (id != 1) continue;
          await _db.customStatement(
            'INSERT OR REPLACE INTO playback_cursors(id, queue_index, '
            'position_ms, duration_ms, mode) VALUES (1, ?, ?, ?, ?)',
            [
              _asInt(map['queueIndex']) ?? 0,
              _asInt(map['positionMs']) ?? 0,
              _asInt(map['durationMs']),
              _asString(map['mode'], 'listLoop'),
            ],
          );
        }
      }

      final rawMeta = payload['meta'];
      if (rawMeta is List) {
        await _db.delete(_db.meta).go();
        for (final map in _mapList(rawMeta)) {
          final key = _asString(map['key']);
          if (key.isEmpty) continue;
          await _db.customStatement(
            'INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)',
            [key, _asString(map['value'])],
          );
        }
      }

      // 重建派生匹配键：它不随备份导出，缺了会让恢复后的规则/打分合并
      // 找不到任何候选（只剩精确匹配）。与入库时用的归一化逻辑保持一致。
      final trackRows = await _db.select(_db.tracks).get();
      for (final row in trackRows) {
        final artistRows = await _db
            .customSelect(
              'SELECT a.name AS name FROM track_artists ta '
              'JOIN artists a ON a.id = ta.artist_id '
              "WHERE ta.track_id = ? AND ta.role = 'main' "
              'ORDER BY ta.position ASC, a.id ASC',
              variables: [Variable.withInt(row.id)],
            )
            .get();
        final artists = [for (final r in artistRows) r.read<String>('name')];
        final keys = computeMatchKeys(title: row.title, artists: artists);
        await _db
            .into(_db.trackSearchKeys)
            .insertOnConflictUpdate(
              TrackSearchKeysCompanion.insert(
                trackId: Value(row.id),
                titleKey: keys.titleKey,
                artistKey: keys.artistKey,
                titleFirstChar: keys.titleFirstChar,
                durationMs: Value(row.durationMs > 0 ? row.durationMs : null),
                versionTag: Value(keys.versionTag),
              ),
            );
      }

      await _relinkFileSourceRowsInternal();
    });
  }

  /// 按 `files` 表里的 `(source_id, path)` 把文件来源的 `file_id` 重连回填。
  ///
  /// 备份恢复后、以及文件源扫描器重建 `files` 后调用；返回本次新回填的
  /// 来源行数。仍无法匹配的 `origin_kind='file'` 来源在 `meta` 中保留
  /// [pendingRelinkMetaKey] = `'1'`，全部匹配后清掉该标记。
  Future<int> relinkFileSourceRows() {
    return _db.transaction(() => _relinkFileSourceRowsInternal());
  }

  Future<int> _relinkFileSourceRowsInternal() async {
    final rows =
        await (_db.select(_db.trackSources)
              ..where((s) => s.originKind.equals('file') & s.fileId.isNull())
              ..orderBy([(s) => OrderingTerm.asc(s.id)]))
            .get();
    var linked = 0;
    for (final row in rows) {
      final path = _filePathFromOriginKey(row.originKey);
      if (path.isEmpty) continue;
      final found = row.fileSourceId != null
          ? await _db
                .customSelect(
                  'SELECT id FROM files WHERE source_id = ? AND path = ? LIMIT 1',
                  variables: [
                    Variable.withInt(row.fileSourceId!),
                    Variable.withString(path),
                  ],
                )
                .get()
          : await _db
                .customSelect(
                  'SELECT id FROM files WHERE path = ? ORDER BY id LIMIT 1',
                  variables: [Variable.withString(path)],
                )
                .get();
      if (found.isEmpty) continue;
      final fileId = found.first.read<int>('id');
      await _db.customUpdate(
        'UPDATE track_sources SET file_id = ? WHERE id = ?',
        variables: [Variable.withInt(fileId), Variable.withInt(row.id)],
        updates: {_db.trackSources},
      );
      linked++;
    }
    final pendingRow = await _db
        .customSelect(
          "SELECT COUNT(*) AS c FROM track_sources "
          "WHERE origin_kind = 'file' AND file_id IS NULL",
        )
        .getSingle();
    final pending = pendingRow.read<int>('c');
    if (pending > 0) {
      await _db.customStatement(
        'INSERT INTO meta(key, value) VALUES (?, ?) '
        'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
        [pendingRelinkMetaKey, '1'],
      );
    } else {
      await _db.customStatement('DELETE FROM meta WHERE key = ?', [
        pendingRelinkMetaKey,
      ]);
    }
    return linked;
  }

  /// 收藏全量恢复（曲目收藏 + 集合条目收藏）。
  Future<void> importFavorites(List<dynamic> entries) async {
    await _db.transaction(() async {
      await (_db.update(
        _db.trackUserState,
      )..where((s) => s.loved.equals(true))).write(
        const TrackUserStateCompanion(
          loved: Value(false),
          favoritePosition: Value(null),
        ),
      );
      await _db.delete(_db.collectionFavorites).go();
      var position = 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final item in entries) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final collectionId = map['collectionId'];
        if (collectionId is String && collectionId.isNotEmpty) {
          final kind = map['kind'];
          if (kind is! String ||
              !const {'playlist', 'album', 'artist'}.contains(kind)) {
            continue;
          }
          final title = map['title'];
          final cover = map['cover'];
          final refJson = map['refJson'];
          await _db.customStatement(
            'INSERT OR REPLACE INTO collection_favorites(id, kind, title, '
            'cover, ref_json, created_at) VALUES (?, ?, ?, ?, ?, ?)',
            [
              collectionId,
              kind,
              title is String ? title : '',
              cover is String ? cover : '',
              refJson is String && refJson.trim().isNotEmpty ? refJson : '{}',
              (map['createdAt'] as num?)?.toInt() ?? 0,
            ],
          );
          continue;
        }
        final trackId = (map['trackId'] as num?)?.toInt();
        if (trackId == null || trackId <= 0) continue;
        final trackExists = await (_db.select(
          _db.tracks,
        )..where((t) => t.id.equals(trackId))).getSingleOrNull();
        if (trackExists == null) continue;
        final createdAt = (map['createdAt'] as num?)?.toInt() ?? 0;
        final pos = (map['position'] as num?)?.toInt() ?? position;
        await _db.customStatement(
          'INSERT INTO track_user_state(track_id, loved, favorite_position, '
          'rating, play_count, last_played_at, created_at, updated_at) '
          'VALUES (?, 1, ?, NULL, 0, NULL, ?, ?) '
          'ON CONFLICT(track_id) DO UPDATE SET '
          'loved = 1, favorite_position = excluded.favorite_position, '
          'updated_at = excluded.updated_at',
          [trackId, pos, createdAt, now],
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
        final trackExists = await (_db.select(
          _db.tracks,
        )..where((t) => t.id.equals(trackId))).getSingleOrNull();
        if (trackExists == null) continue;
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
  ///
  /// 按 id 做 diff（只删备份里没有的行、已有行更新 payload），**不能整表删**
  /// 后重写：`track_sources.plugin_id` 是 `ON DELETE SET NULL`，整表删会
  /// 把全部插件来源的归属清空。逐条写坏数据时事务仍整体回滚。
  Future<void> importPlugins(List<dynamic> entries) async {
    await _db.transaction(() => _importPluginsInTransaction(entries));
  }

  Future<void> _importPluginsInTransaction(List<dynamic> entries) async {
    final incoming = <String, Map<String, dynamic>>{};
    var position = 0;
    for (final item in entries) {
      if (item is! Map) continue;
      final map = <String, dynamic>{
        for (final e in item.entries) '${e.key}': e.value,
      };
      final id = '${item['id'] ?? ''}';
      if (id.isEmpty) continue;
      incoming[id] = {...map, '__position': position};
      position++;
    }
    final existing = await _db.select(_db.plugins).get();
    final keepIds = incoming.keys.toSet();
    for (final row in existing) {
      if (keepIds.contains(row.id)) continue;
      // 占位插件行不是用户插件：保留它，否则 track_sources.plugin_id
      // 会被 ON DELETE SET NULL 清空，来源归属丢失。
      if (isPlaceholderPluginPayload(_decodeMap(row.payload))) continue;
      await (_db.delete(_db.plugins)..where((p) => p.id.equals(row.id))).go();
    }
    for (final entry in incoming.entries) {
      final id = entry.key;
      final payload = Map<String, dynamic>.from(entry.value)
        ..remove('__position');
      final pos = (entry.value['__position'] as int);
      await _db
          .into(_db.plugins)
          .insertOnConflictUpdate(
            PluginsCompanion.insert(
              id: id,
              payload: jsonEncode(payload),
              enabled: Value(payload['enabled'] != false),
              position: Value(pos),
            ),
          );
    }
  }

  /// 覆盖播放快照。
  Future<void> importPlayback(Map<String, dynamic> payload) async {
    final snapshot = PlaybackSnapshot.fromJson(payload);
    if (snapshot == null) return;
    await savePlaybackSnapshot(snapshot, database: _db);
  }

  // ---- 清空（未勾选的范围） ----

  /// 清空某个范围对应的本地数据。未勾选的范围在恢复时要清空。
  Future<void> clearSection(String sectionKey) async {
    switch (sectionKey) {
      case 'library':
        await _db.transaction(() async {
          await _detachQueueFromLibrary();
          await _db.delete(_db.trackVariants).go();
          await _db.delete(_db.trackSources).go();
          await _db.delete(_db.lyrics).go();
          await _db.delete(_db.trackUserState).go();
          await _db.delete(_db.playHistory).go();
          await _db.delete(_db.playlistItems).go();
          await _db.delete(_db.playlists).go();
          await _db.delete(_db.collectionFavorites).go();
          await _db.delete(_db.trackSearchKeys).go();
          await _db.delete(_db.trackArtists).go();
          await _db.delete(_db.trackGenres).go();
          await _db.delete(_db.tracks).go();
          await _db.delete(_db.albums).go();
          await _db.delete(_db.artists).go();
          await _db.delete(_db.genres).go();
          await _db.delete(_db.artworks).go();
          await _db.delete(_db.fileSources).go();
          await _db.delete(_db.meta).go();
        });
      case 'favorites':
        await (_db.update(
          _db.trackUserState,
        )..where((s) => s.loved.equals(true))).write(
          const TrackUserStateCompanion(
            loved: Value(false),
            favoritePosition: Value(null),
          ),
        );
        await _db.delete(_db.collectionFavorites).go();
      case 'history':
        await _db.delete(_db.playHistory).go();
      case 'plugins':
        await _db.delete(_db.plugins).go();
      case 'playback':
        await clearPlaybackSnapshot(database: _db);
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

  // ---- 内部辅助 ----

  /// 删曲目前把队列里引用媒体库 `track_id` 的项转存为 `track_json` 并置空
  /// `track_id`：否则外键 `ON DELETE SET NULL` 会留下两列皆空的非法行，撞
  /// `CHECK ((track_id IS NOT NULL) OR (track_json IS NOT NULL))`。
  ///
  /// 转存前按 `track_id` 读回曲目并写入 JSON；读不到的直接删掉——反正外键
  /// 置空后也是不可恢复的悬空引用。
  Future<void> _detachQueueFromLibrary() async {
    final rows = await (_db.select(
      _db.playbackQueueItems,
    )..where((r) => r.trackId.isNotNull())).get();
    for (final row in rows) {
      final track = await TrackLibraryRepository(_db).loadTrack(row.trackId!);
      if (track == null) {
        await (_db.delete(
          _db.playbackQueueItems,
        )..where((r) => r.position.equals(row.position))).go();
        continue;
      }
      await (_db.update(
        _db.playbackQueueItems,
      )..where((r) => r.position.equals(row.position))).write(
        PlaybackQueueItemsCompanion(
          trackId: const Value(null),
          trackJson: Value(jsonEncode(trackToJson(track))),
        ),
      );
    }
  }

  Future<int> _ensurePluginRow(String pluginId, int now) async {
    final id = pluginId.isEmpty ? 'legacy' : pluginId;
    await _db.customStatement(
      'INSERT OR IGNORE INTO plugins(id, payload, enabled, position) '
      'VALUES (?, ?, 1, (SELECT COALESCE(MAX(position), -1) + 1 FROM plugins))',
      [id, jsonEncode(placeholderPluginPayload(id))],
    );
    return _lastInsertId();
  }

  Future<int> _lastInsertId() async {
    final row = await _db
        .customSelect('SELECT last_insert_rowid() AS id')
        .getSingle();
    return row.read<int>('id');
  }

  /// 从 `origin_key`（`file:<path>` 或 `file:<fileSourceId>:<path>`；旧本地
  /// 归档为 `local:<path>`）取相对路径。
  static String _filePathFromOriginKey(String originKey) {
    if (originKey.startsWith('local:')) return originKey.substring(6);
    if (!originKey.startsWith('file:')) return originKey;
    final rest = originKey.substring(5);
    // 新格式 `file:<id>:<path>`：冒号前是数字文件源 id；路径本身可能含冒号，
    // 只在首段是纯数字时剥离。
    final colon = rest.indexOf(':');
    if (colon > 0) {
      final head = rest.substring(0, colon);
      if (int.tryParse(head) != null) return rest.substring(colon + 1);
    }
    return rest;
  }

  static Map<String, dynamic> _decodeMap(String text) {
    if (text.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final e in decoded.entries) '${e.key}': e.value,
        };
      }
    } catch (_) {
      // 损坏的 JSON 视为空。
    }
    return const {};
  }

  static List<Map<String, dynamic>> _mapList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          <String, dynamic>{for (final e in item.entries) '${e.key}': e.value},
    ];
  }

  static int? _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.round();
    if (value is String) return int.tryParse(value);
    return null;
  }

  static double _asDouble(Object? value, double fallback) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? fallback;
    return fallback;
  }

  static String _asString(Object? value, [String fallback = '']) {
    if (value == null) return fallback;
    return '$value';
  }

  static String? _asStringOrNull(Object? value) {
    if (value == null) return null;
    return '$value';
  }

  static bool _asBool(Object? value, {bool fallback = false}) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final lower = value.toLowerCase();
      if (lower == 'true' || lower == '1') return true;
      if (lower == 'false' || lower == '0') return false;
    }
    return fallback;
  }
}
