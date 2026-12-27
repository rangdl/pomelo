import 'dart:convert';

import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:drift/drift.dart';

import 'package:drift/native.dart';

import 'package:path/path.dart' as p;

import 'package:path_provider/path_provider.dart';

import '../../library/domain/matcher.dart';

import '../../../shared/models/track_source.dart';

import '../../../shared/models/local_source.dart';

import 'tables.dart';

part 'database.g.dart';

/// 本地媒体库数据库（schema v8）。
///
/// 规范实体模型：曲目（`tracks`）+ 实体表（`artists` / `albums` / `genres` /
/// `artworks`），两类播放来源统一挂 `track_sources`（`plugin` / `file`），
/// 用户数据（收藏 / 历史 / 歌单 / 播放队列 / 条目收藏）走各自规范表。
/// 语义见 `docs/local-library-model-refactor.md` §2。
@DriftDatabase(
  tables: [
    Tracks,
    Artists,
    Albums,
    TrackArtists,
    Genres,
    TrackGenres,
    Artworks,
    FileSources,
    Files,
    TrackSources,
    TrackVariants,
    TrackSearchKeys,
    Lyrics,
    TrackUserState,
    PlayHistory,
    Playlists,
    PlaylistItems,
    CollectionFavorites,
    PlaybackQueueItems,
    PlaybackCursors,
    Plugins,
    Meta,
  ],
)
class LibraryDatabase extends _$LibraryDatabase {
  LibraryDatabase(super.e);

  /// 打开磁盘数据库。测试用 [LibraryDatabase.memory] 或直接传
  /// `NativeDatabase.memory()`。
  static Future<LibraryDatabase> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, 'library.sqlite'));
    return LibraryDatabase(_openConnection(file));
  }

  static QueryExecutor _openConnection(File file) {
    return NativeDatabase.createInBackground(file, setup: _enableForeignKeys);
  }

  static void _enableForeignKeys(dynamic db) {
    db.execute('PRAGMA foreign_keys = ON');
  }

  /// 内存库：单测与迁移测试用，不落盘。
  factory LibraryDatabase.memory() {
    return LibraryDatabase(NativeDatabase.memory(setup: _enableForeignKeys));
  }

  @override
  int get schemaVersion => 8;

  /// 建表 + 索引。drift 的 `MigrationStrategy.onCreate` 默认按表定义建表，
  /// 这里额外补上手工索引（只在查询性能关键处建）。
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createIndexes();
    },
    onUpgrade: (m, from, to) async {
      // 旧版本（v1–v6）的 upgrade 历史已折叠：任何低于 v7 的库统一落到
      // v7 一次性迁移（先补齐 v1–v6 需要的中间表，再由 v7 接管）。
      //
      // 设计约束（docs/pitfalls.md）：
      // - 迁移只能在旧版本间前进时用 SQL 文本，不能引用已删除的表 getter；
      // - 迁移过程要可重入：任何步骤都先确认表/列/索引是否存在；
      // - `PRAGMA foreign_keys` 只能在事务外改；迁移体包在事务里，
      //   避免中间状态残留导致下次启动白屏。
      if (to < 7) return;

      // 进入 v7 迁移前先把外键检查关掉（旧表重建/DROP 顺序不受约束）。
      final fkWasOn = (await customSelect(
        'PRAGMA foreign_keys',
      ).getSingle()).read<bool>('foreign_keys');
      if (fkWasOn) {
        await customStatement('PRAGMA foreign_keys = OFF');
      }
      try {
        await transaction(() => _migrateToV7());
      } finally {
        if (fkWasOn) {
          await customStatement('PRAGMA foreign_keys = ON');
        }
      }
      if (to >= 8) {
        await transaction(() => _migrateToV8());
      }
      await _createIndexes();
    },
  );

  /// v7 → v8：新增集合条目收藏表。可重入（建表前先确认是否已存在）。
  Future<void> _migrateToV8() async {
    if (await _tableExists('collection_favorites')) return;
    await createMigrator().createTable(collectionFavorites);
  }

  /// 判断库是否已是完整的 v7 形态：v7 的 `tracks` 有 `uid` 列，v6 没有。
  Future<bool> _isAlreadyV7Shape() async {
    if (!await _tableExists('tracks')) return false;
    return _columnExists('tracks', 'uid');
  }

  /// 表是否存在。迁移要兼容「老版本没有这张表」与「上次迁移执行到一半
  /// 留下的残留状态」两种情况，任何对旧表的读写前都先确认。
  Future<bool> _tableExists(String name) async {
    final rows = await customSelect(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      variables: [Variable.withString(name)],
    ).get();
    return rows.isNotEmpty;
  }

  Future<bool> _columnExists(String table, String column) async {
    final rows = await customSelect('PRAGMA table_info("$table")').get();
    return rows.any((row) => row.read<String>('name') == column);
  }

  /// 列名与旧表列是否存在，避免重复执行时 ALTER 报错。
  Future<void> _addColumnIfMissing(
    String table,
    String column,
    String definition,
  ) async {
    if (!await _tableExists(table)) return;
    if (await _columnExists(table, column)) return;
    await customStatement('ALTER TABLE "$table" ADD COLUMN $definition');
  }

  /// 重命名旧表；若目标旧表名已存在（上次迁移残留），直接沿用。
  Future<void> _renameToLegacy(String table, String legacy) async {
    if (!await _tableExists(table)) return;
    if (await _tableExists(legacy)) {
      // 两张都在说明是中断过的迁移：把原名删掉，保留 legacy 里的数据。
      await customStatement('DROP TABLE "$table"');
      return;
    }
    await customStatement('ALTER TABLE "$table" RENAME TO "$legacy"');
  }

  /// 旧库迁移时若来源引用了已不存在的插件行，会补一条占位行满足外键。
  /// 占位行不是真实插件：读端（插件列表 / 备份）跳过，写端保留。
  Future<void> _migrateToV7() async {
    // 迁移事务已提交但 user_version 未写入（或再次被调用）时，库里已经是
    // 完整的 v7 形态（v6 没有 `uid` 列、v7 有）。这种重入必须直接跳过，
    // 否则会把 v7 的 `tracks` 当成 v6 改名，随后按 v6 列读取直接报错。
    if (await _isAlreadyV7Shape()) return;

    await _prepareV6State();

    // 1. 旧表改名成 *_v6，腾出规范表名（要先于建新表，否则 CREATE IF NOT
    //    EXISTS 会沿用旧表结构、随后新表名就落到旧结构上）。
    await _renameToLegacy('tracks', 'tracks_v6');
    await _renameToLegacy('track_sources', 'track_sources_v6');
    await _renameToLegacy('track_variants', 'track_variants_v6');
    await _renameToLegacy('track_search_keys', 'track_search_keys_v6');
    await _renameToLegacy('favorites', 'favorites_v6');
    await _renameToLegacy('play_history', 'play_history_v6');
    await _renameToLegacy('playback_queue', 'playback_queue_v6');
    await _renameToLegacy('playback_cursors', 'playback_cursors_v6');

    // 2. 建 v7 全部规范表（部分唯一索引稍后由 _createIndexes 建）。
    final migrator = createMigrator();
    await migrator.createAll();

    // 3. 各旧表搬进 v7，逐块可独立重跑。
    await _migratePluginsToV7();
    await _migrateTracksToV7();
    await _migrateSourcesToV7();
    await _migrateVariantsToV7();
    await _migrateSearchKeysToV7();
    await _migrateFavoritesToV7();
    await _migrateHistoryToV7();
    await _migratePlaybackToV7();

    // 4. 清理旧表（snapshots 是 v2 之前的遗留，不单独改名）。
    for (final legacy in const [
      'tracks_v6',
      'track_sources_v6',
      'track_variants_v6',
      'track_search_keys_v6',
      'favorites_v6',
      'play_history_v6',
      'playback_queue_v6',
      'playback_cursors_v6',
      'snapshots',
    ]) {
      if (await _tableExists(legacy)) {
        await customStatement('DROP TABLE "$legacy"');
      }
    }
  }

  /// v1–v6 的升级步骤统一收敛：补上老版本曾经手工加过的列或表，
  /// 让后续 v7 迁移面对的都是完整的 v6 形态。
  Future<void> _prepareV6State() async {
    // v1 → v2：plugins 加 position；v2 → v3：播放快照拆表；
    // v4 → v5：收藏/历史拆表、丢弃旧聚合表；v5 → v6：唯一档位索引。
    await _addColumnIfMissing(
      'plugins',
      'position',
      'INTEGER NOT NULL DEFAULT 0',
    );
    if (await _tableExists('plugins')) {
      await customStatement(
        'UPDATE plugins SET position = (SELECT COUNT(*) FROM plugins AS p2 '
        "WHERE p2.id < plugins.id) WHERE position = 0 AND "
        '(SELECT COUNT(*) FROM plugins AS p2 WHERE p2.id < plugins.id) > 0',
      );
    }

    // 兼容 v1 的 library_entries / listening_stats：v5 起已迁走或丢弃。
    // 旧版本可能停在任意中间态，这里用纯 SQL 补齐 v5–v6 的表（不用已删除的表 getter）。
    if (!await _tableExists('favorites')) {
      await customStatement(
        'CREATE TABLE IF NOT EXISTS favorites(track_id INTEGER NOT NULL '
        'REFERENCES tracks(id) ON DELETE CASCADE, position INTEGER NOT NULL, '
        'created_at INTEGER NOT NULL, PRIMARY KEY (track_id))',
      );
    }
    if (!await _tableExists('play_history')) {
      await customStatement(
        'CREATE TABLE IF NOT EXISTS play_history(id INTEGER PRIMARY KEY '
        'AUTOINCREMENT, track_id INTEGER NOT NULL REFERENCES tracks(id) '
        'ON DELETE CASCADE, played_at INTEGER NOT NULL, listened_ms INTEGER '
        'NOT NULL DEFAULT 0, valid_play INTEGER NOT NULL DEFAULT 0, '
        'completed INTEGER NOT NULL DEFAULT 0)',
      );
    }
    if (!await _tableExists('playback_queue')) {
      await customStatement(
        'CREATE TABLE IF NOT EXISTS playback_queue(position INTEGER NOT NULL '
        'PRIMARY KEY, track_json TEXT NOT NULL)',
      );
    }
    if (!await _tableExists('playback_cursors')) {
      await customStatement(
        'CREATE TABLE IF NOT EXISTS playback_cursors(id INTEGER NOT NULL '
        'PRIMARY KEY, queue_index INTEGER NOT NULL, position_ms INTEGER NOT NULL, '
        'duration_ms INTEGER, mode TEXT NOT NULL)',
      );
    }
    if (!await _tableExists('snapshots')) {
      await customStatement(
        'CREATE TABLE IF NOT EXISTS snapshots(kind TEXT NOT NULL PRIMARY KEY, '
        'payload TEXT NOT NULL)',
      );
    }

    if (await _tableExists('library_entries')) {
      // v1 的收藏条目 → favorites。
      await customStatement(
        'INSERT OR IGNORE INTO favorites(track_id, position, created_at) '
        'SELECT track_id, position, COALESCE(played_at, 0) '
        "FROM library_entries WHERE kind = 'favorite'",
      );
      await customStatement('DROP TABLE library_entries');
    }
    await customStatement('DROP TABLE IF EXISTS listening_stats');

    // v5 → v6 唯一档位索引在 v7 表结构上由 _createIndexes 重建，这里不保留旧索引。
    await customStatement('DROP INDEX IF EXISTS idx_variant_unique');
    if (await _tableExists('track_variants')) {
      await customStatement(
        'DELETE FROM track_variants WHERE id NOT IN '
        '(SELECT MIN(id) FROM track_variants GROUP BY source_pk, quality_key)',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // v6 → v7 逐表迁移
  // ---------------------------------------------------------------------------

  Future<void> _migratePluginsToV7() async {
    if (!await _tableExists('plugins')) return;
    // v7 的 plugins 表结构与 v6 一致；这里补占位插件行（旧来源可能引用
    // 已不存在的插件行，v7 外键要求 plugin_id 必须指向 plugins.id）。
    final rows = await customSelect('SELECT id, payload FROM plugins').get();
    final existing = <String, int>{};
    for (final row in rows) {
      final id = row.read<String>('id');
      existing[id] = 0;
      var payload = row.read<String>('payload');
      var dirty = false;
      if (payload.trim().isEmpty) {
        payload = jsonEncode(placeholderPluginPayload(id));
        dirty = true;
      } else {
        try {
          final decoded = jsonDecode(payload);
          if (decoded is! Map) {
            payload = jsonEncode(placeholderPluginPayload(id));
            dirty = true;
          } else if (decoded['id'] == null) {
            payload = jsonEncode({...decoded, 'id': id});
            dirty = true;
          }
        } catch (_) {
          payload = jsonEncode(placeholderPluginPayload(id));
          dirty = true;
        }
      }
      if (dirty) {
        await customStatement('UPDATE plugins SET payload = ? WHERE id = ?', [
          payload,
          id,
        ]);
      }
    }
    if (await _tableExists('track_sources_v6')) {
      final pluginIds = await customSelect(
        'SELECT DISTINCT plugin_id FROM track_sources_v6 '
        'WHERE plugin_id IS NOT NULL AND plugin_id != \'\'',
      ).get();
      for (final row in pluginIds) {
        final id = row.read<String>('plugin_id');
        if (existing.containsKey(id)) continue;
        await customStatement(
          'INSERT OR IGNORE INTO plugins(id, payload, enabled, position) '
          'VALUES (?, ?, 1, (SELECT COALESCE(MAX(position), -1) + 1 FROM plugins))',
          [id, jsonEncode(placeholderPluginPayload(id))],
        );
      }
    }
  }

  Future<void> _migrateTracksToV7() async {
    if (!await _tableExists('tracks_v6')) return;

    final rows = await customSelect(
      'SELECT id, title, artists, album, artwork, genre, release_date, '
      'duration_ms, created_at, updated_at FROM tracks_v6 ORDER BY id',
    ).get();
    final now = DateTime.now().millisecondsSinceEpoch;

    for (final row in rows) {
      final id = row.read<int>('id');
      final title = row.read<String>('title');
      final artists = _decodeStringList(row.readNullable<String>('artists'));
      final album = (row.readNullable<String>('album') ?? '').trim();
      final artwork = (row.readNullable<String>('artwork') ?? '').trim();
      final genre = (row.readNullable<String>('genre') ?? '').trim();
      final releaseDate = (row.readNullable<String>('release_date') ?? '')
          .trim();
      final durationMs = row.readNullable<int>('duration_ms') ?? 0;
      final createdAt = row.read<int>('created_at');
      final updatedAt = row.read<int>('updated_at');
      final year = _parseYear(releaseDate);
      final keys = computeMatchKeys(title: title, artists: artists);
      final titleSortKey = _titleSortKey(title);

      final albumId = album.isEmpty
          ? null
          : await _upsertAlbum(album, artists, year, now);
      final genreId = genre.isEmpty ? null : await _upsertGenre(genre);
      final artworkId = artwork.isEmpty
          ? null
          : await _upsertArtworkUrl(artwork, now);

      final uid = newUid('track:$id:$title:${artists.join('/')}');
      await customStatement(
        'INSERT INTO tracks(id, uid, title, sort_title, title_sort_key, '
        'album_id, track_no, disc_no, year, duration_ms, composer, lyricist, '
        'artwork_id, created_at, updated_at) '
        'VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, NULL, NULL, ?, ?, ?)',
        [
          id,
          uid,
          title,
          title.isEmpty ? null : title,
          titleSortKey,
          albumId,
          year,
          durationMs,
          artworkId,
          createdAt,
          updatedAt,
        ],
      );

      var position = 0;
      final seenArtists = <String>{};
      for (final artist in artists) {
        final name = artist.trim();
        if (name.isEmpty) continue;
        final artistId = await _upsertArtist(name, now);
        if (seenArtists.add('$artistId')) {
          await customStatement(
            'INSERT OR IGNORE INTO track_artists(track_id, artist_id, role, '
            "position) VALUES (?, ?, 'main', ?)",
            [id, artistId, position++],
          );
        }
      }
      if (genreId != null) {
        await customStatement(
          'INSERT OR IGNORE INTO track_genres(track_id, genre_id) VALUES (?, ?)',
          [id, genreId],
        );
      }
      // 搜索键统一在 _migrateSearchKeysToV7 里按 v7 实体重算；
      // 这里先写一份，让后续增量同步也能覆盖。
      await _writeSearchKeysRaw(id, keys, durationMs);
    }
  }

  Future<void> _migrateSourcesToV7() async {
    if (!await _tableExists('track_sources_v6')) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final trackIds = <int>{
      for (final row in await customSelect('SELECT id FROM tracks').get())
        row.read<int>('id'),
    };

    final rows = await customSelect(
      'SELECT id, track_id, plugin_id, source_key, source_id, raw, '
      'priority, created_at FROM track_sources_v6 ORDER BY id',
    ).get();
    final seen = <String>{};
    for (final row in rows) {
      final oldId = row.read<int>('id');
      final trackId = row.read<int>('track_id');
      if (!trackIds.contains(trackId)) continue;
      var pluginId = (row.readNullable<String>('plugin_id') ?? '').trim();
      final sourceKeyRaw = row.readNullable<String>('source_key');
      final sourceKey = (sourceKeyRaw ?? '').trim().isEmpty
          ? null
          : sourceKeyRaw!.trim();
      final externalId = row.read<String>('source_id');
      final raw = row.readNullable<String>('raw') ?? '{}';
      final priority = row.read<int>('priority');
      final createdAt = row.read<int>('created_at');

      if (pluginId.isEmpty) pluginId = 'legacy';
      if (pluginId == kLocalPluginId) {
        // 旧「本地归档」来源（边听边存写的本地路径）迁为 file 来源。
        final fileSourceId = await _ensureDefaultFileSource(now);
        final fileId = await _upsertFile(fileSourceId, externalId, now);
        // 本地归档来源保持 `local:<path>` 旧 identity，与 `_insertFileSource`
        // 及 `loadSources` 的兼容语义一致（收藏/队列关联不失效）。
        final originKey = '$kLocalIdentityPrefix$externalId';
        final dedupeKey = 'file:$fileSourceId:$fileId:0';
        if (!seen.add(dedupeKey)) continue;
        await customStatement(
          'INSERT INTO track_sources(track_id, origin_kind, plugin_id, '
          'file_source_id, file_id, external_id, source_key, origin_key, '
          'start_ms, end_ms, cue_path, quality_score, priority, payload_json, '
          'added_at, last_seen_at) VALUES (?, ?, NULL, ?, ?, NULL, NULL, ?, '
          '0, NULL, NULL, ?, ?, ?, ?, NULL)',
          [
            trackId,
            'file',
            fileSourceId,
            fileId,
            originKey,
            0,
            priority,
            '{}',
            createdAt,
          ],
        );
        continue;
      }

      await customStatement(
        'INSERT OR IGNORE INTO plugins(id, payload, enabled, position) '
        'VALUES (?, ?, 1, (SELECT COALESCE(MAX(position), -1) + 1 FROM plugins))',
        [pluginId, jsonEncode(placeholderPluginPayload(pluginId))],
      );
      final originKey = _v6Identity(
        pluginId: pluginId,
        sourceKey: sourceKey,
        sourceId: externalId,
      );
      final dedupe = '$pluginId|${sourceKey ?? ''}|$externalId';
      if (!seen.add(dedupe)) continue;
      final qualityScore = await _qualityScoreForLegacySource(oldId);
      await customStatement(
        'INSERT INTO track_sources(track_id, origin_kind, plugin_id, '
        'file_source_id, file_id, external_id, source_key, origin_key, '
        'start_ms, end_ms, cue_path, quality_score, priority, payload_json, '
        'added_at, last_seen_at) VALUES (?, ?, ?, NULL, NULL, ?, ?, ?, '
        '0, NULL, NULL, ?, ?, ?, ?, NULL)',
        [
          trackId,
          'plugin',
          pluginId,
          externalId,
          sourceKey,
          originKey,
          qualityScore,
          priority,
          raw,
          createdAt,
        ],
      );
    }
  }

  Future<int> _qualityScoreForLegacySource(int oldSourceId) async {
    if (!await _tableExists('track_variants_v6')) return 0;
    final rows = await customSelect(
      'SELECT quality_key, bitrate, sample_rate, bit_depth FROM '
      'track_variants_v6 WHERE source_pk = ?',
      variables: [Variable.withInt(oldSourceId)],
    ).get();
    var best = 0;
    for (final row in rows) {
      final score = qualityScoreOf(
        TrackVariant(
          qualityKey: row.read<String>('quality_key'),
          bitrate: row.readNullable<int>('bitrate'),
          sampleRate: row.readNullable<int>('sample_rate'),
          bitDepth: row.readNullable<int>('bit_depth'),
        ),
      );
      if (score > best) best = score;
    }
    return best;
  }

  Future<void> _migrateVariantsToV7() async {
    if (!await _tableExists('track_variants_v6')) return;
    // 旧来源 id → 新来源 id 按 (plugin_id, source_key, external_id) /
    // (file_source_id, file_id, start_ms) 重建映射，避免依赖 AUTOINCREMENT
    // 恰好保持原值。
    final legacySources = await customSelect(
      'SELECT id, track_id, plugin_id, source_key, source_id FROM '
      'track_sources_v6 ORDER BY id',
    ).get();
    final mapping = <int, int?>{};
    for (final row in legacySources) {
      final oldId = row.read<int>('id');
      final pluginId = (row.readNullable<String>('plugin_id') ?? '').trim();
      final sourceKeyRaw = row.readNullable<String>('source_key');
      final sourceKey = (sourceKeyRaw ?? '').trim().isEmpty
          ? null
          : sourceKeyRaw!.trim();
      final externalId = row.read<String>('source_id');
      if (pluginId == kLocalPluginId) {
        final fileSourceId = await _findDefaultFileSource();
        if (fileSourceId == null) continue;
        final fileId = await _findFile(fileSourceId, externalId);
        if (fileId == null) continue;
        final hit = await customSelect(
          "SELECT id FROM track_sources WHERE origin_kind = 'file' AND "
          'file_source_id = ? AND file_id = ? AND start_ms = 0 LIMIT 1',
          variables: [Variable.withInt(fileSourceId), Variable.withInt(fileId)],
        ).get();
        if (hit.isNotEmpty) mapping[oldId] = hit.first.read<int>('id');
        continue;
      }
      if (pluginId.isEmpty) continue;
      final hit = await customSelect(
        "SELECT id FROM track_sources WHERE origin_kind = 'plugin' AND "
        "plugin_id = ? AND COALESCE(source_key, '') = ? AND "
        'external_id = ? LIMIT 1',
        variables: [
          Variable.withString(pluginId),
          Variable.withString(sourceKey ?? ''),
          Variable.withString(externalId),
        ],
      ).get();
      if (hit.isNotEmpty) mapping[oldId] = hit.first.read<int>('id');
    }
    if (mapping.isEmpty) return;

    final rows = await customSelect(
      'SELECT source_pk, quality_key, bitrate, sample_rate, bit_depth, '
      'format, available FROM track_variants_v6 ORDER BY id',
    ).get();
    for (final row in rows) {
      final newSourceId = mapping[row.read<int>('source_pk')];
      if (newSourceId == null) continue;
      await customStatement(
        'INSERT OR IGNORE INTO track_variants(source_id, quality_key, bitrate, '
        'sample_rate, bit_depth, format, available) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          newSourceId,
          row.read<String>('quality_key'),
          row.readNullable<int>('bitrate'),
          row.readNullable<int>('sample_rate'),
          row.readNullable<int>('bit_depth'),
          row.readNullable<String>('format'),
          (row.read<int>('available') == 0) ? 0 : 1,
        ],
      );
    }
  }

  Future<void> _migrateSearchKeysToV7() async {
    if (!await _tableExists('track_search_keys_v6')) return;
    final rows = await customSelect(
      'SELECT track_id, title_key, artist_key, title_first_char, duration_ms, '
      'version_tag FROM track_search_keys_v6',
    ).get();
    for (final row in rows) {
      final trackId = row.read<int>('track_id');
      // 只给已迁到 v7 的曲目补键；其它键由 _migrateTracksToV7 现算写入。
      await customStatement(
        'INSERT OR IGNORE INTO track_search_keys(track_id, title_key, '
        'artist_key, title_first_char, duration_ms, version_tag) '
        'SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS '
        '(SELECT 1 FROM tracks WHERE id = ?)',
        [
          trackId,
          row.read<String>('title_key'),
          row.read<String>('artist_key'),
          row.read<String>('title_first_char'),
          row.readNullable<int>('duration_ms'),
          row.readNullable<String>('version_tag') ?? '',
          trackId,
        ],
      );
    }
  }

  Future<void> _migrateFavoritesToV7() async {
    if (!await _tableExists('favorites_v6')) return;
    final rows = await customSelect(
      'SELECT track_id, position, created_at FROM favorites_v6',
    ).get();
    for (final row in rows) {
      await customStatement(
        'INSERT OR IGNORE INTO track_user_state(track_id, loved, '
        'favorite_position, rating, play_count, last_played_at, created_at, '
        'updated_at) SELECT id, 1, ?, NULL, 0, NULL, ?, ? FROM tracks '
        'WHERE id = ?',
        [
          row.read<int>('position'),
          row.read<int>('created_at'),
          row.read<int>('created_at'),
          row.read<int>('track_id'),
        ],
      );
    }
  }

  Future<void> _migrateHistoryToV7() async {
    if (!await _tableExists('play_history_v6')) return;
    await _addColumnIfMissing('play_history_v6', 'device_id', 'TEXT NULL');
    await _addColumnIfMissing(
      'play_history_v6',
      'scrobbled',
      'INTEGER NOT NULL DEFAULT 0',
    );
    await customStatement(
      'INSERT OR IGNORE INTO play_history(id, track_id, device_id, played_at, '
      'listened_ms, valid_play, completed, scrobbled) '
      'SELECT id, track_id, NULL, played_at, listened_ms, valid_play, '
      'completed, 0 FROM play_history_v6 '
      'WHERE track_id IN (SELECT id FROM tracks)',
    );
    // 回填 track_user_state 的播放统计（聚合所有历史）。
    final stats = await customSelect(
      'SELECT track_id, COUNT(*) AS play_count, MAX(played_at) AS last_played '
      'FROM play_history GROUP BY track_id',
    ).get();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final row in stats) {
      await customStatement(
        'INSERT INTO track_user_state(track_id, loved, favorite_position, '
        'rating, play_count, last_played_at, created_at, updated_at) '
        'VALUES (?, 0, NULL, NULL, ?, ?, ?, ?) '
        'ON CONFLICT(track_id) DO UPDATE SET '
        'play_count = MAX(play_count, excluded.play_count), '
        'last_played_at = CASE WHEN last_played_at IS NULL OR '
        'last_played_at < excluded.last_played_at '
        'THEN excluded.last_played_at ELSE last_played_at END, '
        'updated_at = excluded.updated_at',
        [
          row.read<int>('track_id'),
          row.read<int>('play_count'),
          row.readNullable<int>('last_played'),
          now,
          now,
        ],
      );
    }
  }

  Future<void> _migratePlaybackToV7() async {
    // 队列与游标可能来自：
    // - v3+ 新表：playback_queue_v6 / playback_cursors_v6；
    // - v2 遗留：snapshots(kind='playback') 的整份 JSON。
    var hasCursor = false;
    if (await _tableExists('playback_cursors_v6')) {
      final rows = await customSelect(
        'SELECT queue_index, position_ms, duration_ms, mode FROM '
        'playback_cursors_v6 WHERE id = 1',
      ).get();
      if (rows.isNotEmpty) {
        final row = rows.first;
        hasCursor = true;
        await customStatement(
          'INSERT OR REPLACE INTO playback_cursors(id, queue_index, '
          'position_ms, duration_ms, mode) VALUES (1, ?, ?, ?, ?)',
          [
            row.read<int>('queue_index'),
            row.read<int>('position_ms'),
            row.readNullable<int>('duration_ms'),
            row.read<String>('mode'),
          ],
        );
      }
    }

    var migratedQueue = false;
    if (await _tableExists('playback_queue_v6')) {
      final rows = await customSelect(
        'SELECT position, track_json FROM playback_queue_v6 ORDER BY position',
      ).get();
      final trackIds = <int>{
        for (final row in await customSelect('SELECT id FROM tracks').get())
          row.read<int>('id'),
      };
      var outPos = 0;
      for (final row in rows) {
        final raw = row.read<String>('track_json');
        final parsed = _parseLegacyQueueTrack(raw, trackIds);
        if (parsed == null) continue;
        final trackId = parsed.trackId;
        final trackJson = parsed.trackJson;
        await customStatement(
          'INSERT OR REPLACE INTO playback_queue_items(position, track_id, '
          'track_json) VALUES (?, ?, ?)',
          [outPos, trackId, trackJson],
        );
        migratedQueue = true;
        outPos += 1;
      }
      if (outPos > 0) {
        // 游标下标要跟着有效队列重新映射：旧位置越界时夹到末位。
        if (hasCursor) {
          await customStatement(
            'UPDATE playback_cursors SET queue_index = MAX(0, MIN(queue_index, '
            '(SELECT COUNT(*) - 1 FROM playback_queue_items))) WHERE id = 1',
          );
        }
      }
    }

    if (!migratedQueue && !hasCursor && await _tableExists('snapshots')) {
      final rows = await customSelect(
        "SELECT payload FROM snapshots WHERE kind = 'playback'",
      ).get();
      if (rows.isNotEmpty) {
        try {
          final decoded = jsonDecode(rows.first.read<String>('payload'));
          if (decoded is Map) {
            final trackIds = <int>{
              for (final row in await customSelect(
                'SELECT id FROM tracks',
              ).get())
                row.read<int>('id'),
            };
            final queueRaw = decoded['queue'];
            var pos = 0;
            if (queueRaw is List) {
              for (final item in queueRaw) {
                if (item is! Map) continue;
                final parsed = _parseLegacyQueueTrack(
                  jsonEncode(item),
                  trackIds,
                );
                if (parsed == null) continue;
                await customStatement(
                  'INSERT OR REPLACE INTO playback_queue_items(position, '
                  'track_id, track_json) VALUES (?, ?, ?)',
                  [pos++, parsed.trackId, parsed.trackJson],
                );
              }
            }
            if (pos > 0) {
              final index = decoded['index'] is int
                  ? (decoded['index'] as int)
                  : 0;
              // 快照格式（`PlaybackSnapshot.toJson`）用 `positionMs`；
              // 兼容早期手写的 `position` 字段名。
              final positionRaw = decoded['positionMs'] ?? decoded['position'];
              final position = positionRaw is int
                  ? positionRaw
                  : int.tryParse('${positionRaw ?? 0}') ?? 0;
              final mode = (decoded['mode'] ?? '').toString();
              final duration = decoded['durationMs'];
              await customStatement(
                'INSERT OR REPLACE INTO playback_cursors(id, queue_index, '
                'position_ms, duration_ms, mode) VALUES (1, ?, ?, ?, ?)',
                [
                  index.clamp(0, pos - 1),
                  position < 0 ? 0 : position,
                  duration is int ? duration : null,
                  mode.isEmpty ? 'listLoop' : mode,
                ],
              );
            }
          }
        } catch (_) {
          // 旧快照 JSON 损坏，丢弃（不阻塞启动）。
        }
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 迁移辅助
  // ---------------------------------------------------------------------------

  Future<int> _upsertArtist(String name, int now) async {
    final norm = nameNormOf(name);
    if (norm.isEmpty) return _upsertArtistByRaw(name, now);
    final rows = await customSelect(
      'SELECT id FROM artists WHERE name_norm = ? LIMIT 1',
      variables: [Variable.withString(norm)],
    ).get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    final uid = newUid('artist:$norm');
    await customStatement(
      'INSERT INTO artists(uid, name, sort_name, name_norm, artwork_id, '
      'created_at, updated_at) VALUES (?, ?, ?, ?, NULL, ?, ?)',
      [uid, name, name, norm, now, now],
    );
    return await _lastInsertId();
  }

  Future<int> _upsertArtistByRaw(String name, int now) async {
    final uid = newUid('artist-raw:$name');
    await customStatement(
      'INSERT INTO artists(uid, name, sort_name, name_norm, artwork_id, '
      'created_at, updated_at) VALUES (?, ?, ?, ?, NULL, ?, ?)',
      [uid, name, name, name, now, now],
    );
    return await _lastInsertId();
  }

  Future<int> _upsertAlbum(
    String title,
    List<String> artists,
    int? year,
    int now,
  ) async {
    final titleNorm = nameNormOf(title);
    final artistNorm = nameNormOf(artists.join('|'));
    final rows = await customSelect(
      'SELECT id FROM albums WHERE title_norm = ? AND artist_norm = ? LIMIT 1',
      variables: [
        Variable.withString(titleNorm),
        Variable.withString(artistNorm),
      ],
    ).get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    final uid = newUid('album:$titleNorm:$artistNorm');
    await customStatement(
      'INSERT INTO albums(uid, title, title_norm, artist_norm, year, '
      'artwork_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, NULL, ?, ?)',
      [uid, title, titleNorm, artistNorm, year, now, now],
    );
    return await _lastInsertId();
  }

  Future<int> _upsertGenre(String name) async {
    final rows = await customSelect(
      'SELECT id FROM genres WHERE name = ? LIMIT 1',
      variables: [Variable.withString(name)],
    ).get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await customStatement('INSERT INTO genres(name) VALUES (?)', [name]);
    return await _lastInsertId();
  }

  Future<int> _upsertArtworkUrl(String url, int now) async {
    final hash = artworkHashForUrl(url);
    final rows = await customSelect(
      'SELECT id FROM artworks WHERE hash = ? LIMIT 1',
      variables: [Variable.withString(hash)],
    ).get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await customStatement(
      "INSERT INTO artworks(hash, source, url, width, height, palette, "
      "cache_path, created_at) VALUES (?, 'remote', ?, NULL, NULL, NULL, '', ?)",
      [hash, url, now],
    );
    return await _lastInsertId();
  }

  Future<int> _ensureDefaultFileSource(int now) async {
    final existing = await _findDefaultFileSource();
    if (existing != null) return existing;
    final uid = newUid('file-source:local');
    await customStatement(
      "INSERT INTO file_sources(uid, kind, name, root_path, config_json, "
      "credential_ref, enabled, priority, last_scan_at, created_at, updated_at) "
      "VALUES (?, 'local', '本地目录', '', '{}', NULL, 1, 0, NULL, ?, ?)",
      [uid, now, now],
    );
    return await _lastInsertId();
  }

  Future<int?> _findDefaultFileSource() async {
    final rows = await customSelect(
      "SELECT id FROM file_sources WHERE kind = 'local' ORDER BY id LIMIT 1",
    ).get();
    return rows.isEmpty ? null : rows.first.read<int>('id');
  }

  Future<int> _upsertFile(int sourceId, String path, int now) async {
    final existing = await _findFile(sourceId, path);
    if (existing != null) return existing;
    await customStatement(
      'INSERT INTO files(source_id, path, size, mtime_ms, tag_hash, '
      "scan_state, scan_error, audio_json, fingerprint, last_seen_at) "
      "VALUES (?, ?, 0, 0, NULL, 'pending', NULL, NULL, NULL, ?)",
      [sourceId, path, now],
    );
    return await _lastInsertId();
  }

  Future<int?> _findFile(int sourceId, String path) async {
    final rows = await customSelect(
      'SELECT id FROM files WHERE source_id = ? AND path = ? LIMIT 1',
      variables: [Variable.withInt(sourceId), Variable.withString(path)],
    ).get();
    return rows.isEmpty ? null : rows.first.read<int>('id');
  }

  Future<void> _writeSearchKeysRaw(
    int trackId,
    MatchKeys keys,
    int durationMs,
  ) async {
    await customStatement(
      'INSERT OR REPLACE INTO track_search_keys(track_id, title_key, '
      'artist_key, title_first_char, duration_ms, version_tag) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        trackId,
        keys.titleKey,
        keys.artistKey,
        keys.titleFirstChar,
        durationMs > 0 ? durationMs : null,
        keys.versionTag,
      ],
    );
  }

  Future<int> _lastInsertId() async {
    final row = await customSelect('SELECT last_insert_rowid() AS id')
        .getSingle();
    return row.read<int>('id');
  }

  /// 解析旧队列 `track_json`：能识别为本地库曲目（且曲目仍在 `tracks` 中）
  /// 则只存 `track_id`，否则保留原 `track_json`（未入库/已删曲目继续留在
  /// 队列里）；原条目带 `id` 但曲目已不存在时清掉 `id` 再存，避免加载时
  /// 指向不存在的媒体库行。
  ({int? trackId, String? trackJson})? _parseLegacyQueueTrack(
    String raw,
    Set<int> existingTrackIds,
  ) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['trackSources'] is! List) return null;
      final idRaw = decoded['id'];
      final trackId = idRaw is int ? idRaw : int.tryParse('${idRaw ?? ''}');
      if (trackId != null &&
          trackId > 0 &&
          existingTrackIds.contains(trackId)) {
        return (trackId: trackId, trackJson: null);
      }
      if (idRaw != null) {
        final stripped = <String, dynamic>{
          for (final e in decoded.entries) '${e.key}': e.value,
        }..remove('id');
        return (trackId: null, trackJson: jsonEncode(stripped));
      }
      return (trackId: null, trackJson: raw);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 创建/迁移后索引（含两个部分唯一索引）
  // ---------------------------------------------------------------------------

  Future<void> _createIndexes() async {
    // 插件来源：同一插件 + 音源 key + 条目 id 唯一（沿用旧 identity 语义）。
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_source_plugin_unique '
      'ON track_sources(plugin_id, source_key, external_id) '
      "WHERE origin_kind = 'plugin'",
    );
    // 文件来源：同一文件可因 CUE 拆多条；非 CUE 时 (file_id, start_ms=0) 唯一。
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_source_file_unique '
      'ON track_sources(file_source_id, file_id, start_ms) '
      "WHERE origin_kind = 'file'",
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_source_track '
      'ON track_sources(track_id, priority, quality_score)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_tracks_album ON tracks(album_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_tracks_artwork ON tracks(artwork_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_tracks_title_sort ON tracks(title_sort_key)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_track_artists_artist '
      'ON track_artists(artist_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_track_genres_genre '
      'ON track_genres(genre_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_title_key ON track_search_keys(title_key)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_first_char '
      'ON track_search_keys(title_first_char, duration_ms)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_history_recent '
      'ON play_history(played_at DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_history_track '
      'ON play_history(track_id, played_at DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_user_state_loved '
      'ON track_user_state(loved, favorite_position)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_lyrics_track ON lyrics(track_id, is_active)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_playback_queue_track '
      'ON playback_queue_items(track_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_playlist_items_track '
      'ON playlist_items(track_id)',
    );
  }
}

// ---------------------------------------------------------------------------
// 纯函数：迁移与仓库共用的归一化 / uid
// ---------------------------------------------------------------------------

/// 占位插件行的显式标记字段。
///
/// 当 `track_sources.plugin_id` 引用的插件行不存在时（旧库迁移、备份恢复
/// 时插件段缺失或被清空），为满足外键会补一行占位记录。它**不是真实插件**：
/// - `PluginRepository` 加载时跳过，不显示在插件列表里；
/// - 备份导出时过滤，不随备份到处传播；
/// - `PluginRepository` 写库时保留占位行，不因 keepIds 不含它而被删掉
///   （删掉会触发 `ON DELETE SET NULL`，让来源失联）；
/// - 真实插件以同 id 安装/恢复时 `insertOnConflictUpdate` 覆盖它，来源
///   自动重新关联。
const String kPlaceholderPluginFlag = '__placeholder';

/// 占位插件行的 payload。
Map<String, Object?> placeholderPluginPayload(String pluginId) => {
  'id': pluginId,
  kPlaceholderPluginFlag: true,
};

/// 是否为占位插件 payload（供插件仓库与备份过滤）。
bool isPlaceholderPluginPayload(Map<dynamic, dynamic>? payload) =>
    payload != null && payload[kPlaceholderPluginFlag] == true;

/// 封面 URL 的内容占位 hash：实际下载后按内容 hash 合并。
String artworkHashForUrl(String url) =>
    sha256.convert(utf8.encode(url)).toString();

/// 生成稳定 UUIDv4（同一 seed 迁移可重入，重复生成同一值）。
String newUid(String seed) {
  // 走 sha256 截取 16 字节；按 UUIDv4 位掩码设 version/variant。
  final digest = sha256.convert(utf8.encode(seed)).bytes;
  final bytes = List<int>.from(digest.sublist(0, 16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int from, int to) => bytes
      .sublist(from, to)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

/// 归一化名（用于 `name_norm` / `title_norm`）：小写、去首尾空白、压缩空白。
String nameNormOf(String value) {
  return value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
}

/// 曲目排序键（当前为归一化后的标题；拼音排序后续再补）。
String _titleSortKey(String title) => nameNormOf(title);

/// 从发行日期字符串里提取 4 位年份。
int? _parseYear(String releaseDate) {
  final match = RegExp(r'(\d{4})').firstMatch(releaseDate);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  if (year == null || year < 1000 || year > 9999) return null;
  return year;
}

List<String> _decodeStringList(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const <String>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return [
        for (final item in decoded)
          if ('$item'.trim().isNotEmpty) '$item'.trim(),
      ];
    }
  } catch (_) {
    // 损坏的旧 JSON：当作单个歌手。
  }
  final text = raw.trim();
  return text.isEmpty ? const <String>[] : [text];
}

/// v6 的 identity 规则（与 `TrackSource.identity` 一致）。
String _v6Identity({
  required String pluginId,
  required String? sourceKey,
  required String sourceId,
}) {
  if (sourceKey != null && sourceKey.isNotEmpty) {
    return '$sourceKey:$sourceId';
  }
  return '$pluginId:$sourceId';
}

/// 由音质档位推导选源评分（无损 / 码率 / 采样率 / 位深）。
int qualityScoreOf(TrackVariant variant) {
  switch (variant.qualityKey) {
    case kQualityFlac24bit:
      return 100;
    case kQualityFlac:
      return 90;
    case kQuality320k:
      return 60;
    case kQuality128k:
      return 40;
    default:
      return 30;
  }
}
