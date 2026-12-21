import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// v6 → v7 一次性迁移（schema v7 规范实体模型）。
///
/// 用 `NativeDatabase.memory(setup:)` 预建一份完整的 v6 表结构并塞入种子
/// 数据，再交给 `LibraryDatabase` 打开触发 `onUpgrade(6, 7)`；断言覆盖：
/// - 旧来源 → 新 `track_sources`（含本地来源转 file、raw → payload_json、
///   priority / quality_score）；
/// - 曲目展示字段拆成规范实体；
/// - uid 唯一、搜索键重算；
/// - 收藏 → `track_user_state`、历史 → 聚合回填；
/// - 队列 / 游标 / snapshots 回落迁移；
/// - 旧表清理、占位插件行标记；
/// - 重复执行幂等（已是 v7 形态时不再破坏数据）。
void main() {
  /// v6 的表结构：与 `git show HEAD~:lib/features/library/data/tables.dart`
  /// 一致（去掉 v7 才有的列/表）。
  const v6Schema = <String>[
    '''
    CREATE TABLE tracks (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      artists TEXT NOT NULL,
      album TEXT NOT NULL DEFAULT '',
      artwork TEXT NOT NULL DEFAULT '',
      genre TEXT NOT NULL DEFAULT '',
      release_date TEXT NOT NULL DEFAULT '',
      duration_ms INTEGER NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    )
    ''',
    '''
    CREATE TABLE track_sources (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
      plugin_id TEXT NOT NULL,
      source_key TEXT NULL,
      source_id TEXT NOT NULL,
      raw TEXT NOT NULL DEFAULT '{}',
      match_kind TEXT NOT NULL DEFAULT 'new',
      match_score REAL NULL,
      priority INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    )
    ''',
    '''
    CREATE TABLE track_variants (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      source_pk INTEGER NOT NULL REFERENCES track_sources(id) ON DELETE CASCADE,
      quality_key TEXT NOT NULL,
      bitrate INTEGER NULL,
      sample_rate INTEGER NULL,
      bit_depth INTEGER NULL,
      format TEXT NULL,
      available INTEGER NOT NULL DEFAULT 1,
      UNIQUE (source_pk, quality_key)
    )
    ''',
    '''
    CREATE TABLE track_search_keys (
      track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
      title_key TEXT NOT NULL,
      artist_key TEXT NOT NULL,
      title_first_char TEXT NOT NULL,
      duration_ms INTEGER NULL,
      version_tag TEXT NOT NULL DEFAULT '',
      PRIMARY KEY (track_id)
    )
    ''',
    '''
    CREATE TABLE favorites (
      track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
      position INTEGER NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (track_id)
    )
    ''',
    '''
    CREATE TABLE play_history (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
      played_at INTEGER NOT NULL,
      listened_ms INTEGER NOT NULL DEFAULT 0,
      valid_play INTEGER NOT NULL DEFAULT 0,
      completed INTEGER NOT NULL DEFAULT 0
    )
    ''',
    '''
    CREATE TABLE snapshots (
      kind TEXT NOT NULL PRIMARY KEY,
      payload TEXT NOT NULL
    )
    ''',
    '''
    CREATE TABLE playback_queue (
      position INTEGER NOT NULL PRIMARY KEY,
      track_json TEXT NOT NULL
    )
    ''',
    '''
    CREATE TABLE playback_cursors (
      id INTEGER NOT NULL PRIMARY KEY,
      queue_index INTEGER NOT NULL,
      position_ms INTEGER NOT NULL,
      duration_ms INTEGER NULL,
      mode TEXT NOT NULL
    )
    ''',
    '''
    CREATE TABLE plugins (
      id TEXT NOT NULL PRIMARY KEY,
      payload TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 1,
      position INTEGER NOT NULL DEFAULT 0
    )
    ''',
    '''
    CREATE TABLE meta (
      key TEXT NOT NULL PRIMARY KEY,
      value TEXT NOT NULL
    )
    ''',
  ];

  /// 构造一个已处于 v6、带种子数据的库并打开迁移。
  LibraryDatabase openV6With(void Function(dynamic db) seed) {
    return LibraryDatabase(
      NativeDatabase.memory(
        setup: (db) {
          db.execute('PRAGMA foreign_keys = ON');
          for (final sql in v6Schema) {
            db.execute(sql);
          }
          seed(db);
          db.userVersion = 6;
        },
      ),
    );
  }

  void exec(dynamic db, String sql, [List<Object?> params = const []]) {
    db.execute(sql, params);
  }

  /// 标准种子：两首歌（一首双来源、一首单来源）、声音/专辑/流派/封面、
  /// 收藏、两条播放历史、队列（已入库 + 未入库 + 损坏）、游标、插件。
  void seedStandard(dynamic db) {
    // 插件：pm.kugou 是真实插件；pm.ghost 只被来源引用、plugins 表里没有。
    exec(
      db,
      'INSERT INTO plugins(id, payload, enabled, position) VALUES (?, ?, 1, 0)',
      [
        'pm.kugou',
        '{"id":"pm.kugou","name":"酷狗","platform":"kugou","source":"//ks"}',
      ],
    );

    exec(
      db,
      'INSERT INTO tracks(id, title, artists, album, artwork, genre, '
      'release_date, duration_ms, created_at, updated_at) '
      'VALUES (1, ?, ?, ?, ?, ?, ?, 269000, 100, 200)',
      ['晴天', '["周杰伦"]', '叶惠美', 'https://img/cover.jpg', 'Pop', '2003-07-31'],
    );
    exec(
      db,
      'INSERT INTO tracks(id, title, artists, album, artwork, genre, '
      'release_date, duration_ms, created_at, updated_at) '
      'VALUES (2, ?, ?, ?, ?, ?, ?, 200000, 300, 400)',
      ['七里香', '["周杰伦", "方文山"]', '', '', '', ''],
    );

    // 来源：track 1 两条插件来源（带 sourceKey / 无 sourceKey），
    // track 2 一条本地来源（边听边存的旧形态）。
    exec(
      db,
      'INSERT INTO track_sources(id, track_id, plugin_id, source_key, '
      'source_id, raw, priority, created_at) '
      'VALUES (10, 1, ?, ?, ?, ?, 0, 500)',
      ['pm.kugou', 'kg', 'abc', '{"id":"abc","platform":"kugou"}'],
    );
    exec(
      db,
      'INSERT INTO track_sources(id, track_id, plugin_id, source_key, '
      'source_id, raw, priority, created_at) '
      'VALUES (11, 1, ?, NULL, ?, ?, 1, 600)',
      ['pm.ghost', 'ghost-1', '{"id":"ghost-1"}'],
    );
    exec(
      db,
      'INSERT INTO track_sources(id, track_id, plugin_id, source_key, '
      'source_id, raw, priority, created_at) '
      'VALUES (12, 2, ?, NULL, ?, ?, 0, 700)',
      [kLocalPluginId, '/music/七里香.flac', '{}'],
    );

    // 档位：source 10 有 320k + flac（推导 quality_score）。
    exec(
      db,
      'INSERT INTO track_variants(source_pk, quality_key, bitrate, '
      'sample_rate, bit_depth, format, available) '
      'VALUES (10, ?, 320, NULL, NULL, ?, 1)',
      [kQuality320k, 'mp3'],
    );
    exec(
      db,
      'INSERT INTO track_variants(source_pk, quality_key, bitrate, '
      'sample_rate, bit_depth, format, available) '
      'VALUES (10, ?, NULL, 44100, 16, ?, 1)',
      [kQualityFlac, 'flac'],
    );

    exec(
      db,
      'INSERT INTO track_search_keys(track_id, title_key, artist_key, '
      'title_first_char, duration_ms, version_tag) '
      "VALUES (1, 'old-key', 'old-artist', 'q', 269000, '')",
    );

    exec(
      db,
      'INSERT INTO favorites(track_id, position, created_at) VALUES (1, 0, 800)',
    );

    exec(
      db,
      'INSERT INTO play_history(id, track_id, played_at, listened_ms, '
      'valid_play, completed) VALUES (1, 1, 1000, 40000, 1, 0)',
    );
    exec(
      db,
      'INSERT INTO play_history(id, track_id, played_at, listened_ms, '
      'valid_play, completed) VALUES (2, 1, 2000, 30000, 1, 1)',
    );

    // 队列：已入库（id=1）、未入库（id=null）、以及一条损坏的 JSON。
    exec(db, 'INSERT INTO playback_queue(position, track_json) VALUES (0, ?)', [
      '{"id":1,"title":"晴天","trackSources":[{"id":"abc",'
          '"pluginId":"pm.kugou","sourceKey":"kg"}]}',
    ]);
    exec(db, 'INSERT INTO playback_queue(position, track_json) VALUES (1, ?)', [
      '{"id":null,"title":"未入库","trackSources":[{"id":"x",'
          '"pluginId":"pm.kugou","sourceKey":"kg"}]}',
    ]);
    exec(db, 'INSERT INTO playback_queue(position, track_json) VALUES (2, ?)', [
      '{坏数据',
    ]);
    exec(
      db,
      'INSERT INTO playback_cursors(id, queue_index, position_ms, duration_ms, '
      'mode) VALUES (1, 1, 1234, 180000, ?)',
      ['singleLoop'],
    );
  }

  test('v6 种子数据完整迁到 v7：来源、实体、用户数据、队列与清理', () async {
    final db = openV6With(seedStandard);
    addTearDown(db.close);

    // 触发打开（_runMigrations 会执行 onUpgrade 6→7）。
    final tracks = await db.select(db.tracks).get();
    expect(tracks.map((t) => t.id), [1, 2]);

    // ---- 曲目与实体拆分 ----
    final t1 = await TrackLibraryRepository(db).loadTrack(1);
    expect(t1, isNotNull);
    expect(t1!.uid, isNotEmpty);
    expect(t1.title, '晴天');
    expect(t1.artists, ['周杰伦']);
    expect(t1.album, '叶惠美');
    expect(t1.genre, 'Pop');
    expect(t1.artwork, 'https://img/cover.jpg');
    expect(t1.year, 2003);
    expect(t1.duration, const Duration(milliseconds: 269000));

    final t2 = await TrackLibraryRepository(db).loadTrack(2);
    expect(t2!.artists, ['周杰伦', '方文山']);
    expect(t2.album, '');
    expect(t2.artwork, '');
    expect(t2.year, isNull);

    // 实体表落地且不重复。
    final artists = await db.select(db.artists).get();
    expect(artists.map((a) => a.name).toSet(), {'周杰伦', '方文山'});
    final albums = await db.select(db.albums).get();
    expect(albums.map((a) => a.title), ['叶惠美']);
    final genres = await db.select(db.genres).get();
    expect(genres.map((g) => g.name), ['Pop']);
    final artworks = await db.select(db.artworks).get();
    expect(artworks.single.url, 'https://img/cover.jpg');
    expect(artworks.single.hash, artworkHashForUrl('https://img/cover.jpg'));
    final trackArtists = await db.select(db.trackArtists).get();
    expect(
      trackArtists.where((a) => a.trackId == 2).length,
      2,
      reason: '多歌手都要保留',
    );

    // uid 唯一且非空。
    expect(tracks.every((t) => t.uid.isNotEmpty), isTrue);
    expect(tracks.map((t) => t.uid).toSet().length, 2);

    // ---- 来源映射 ----
    final sources = await db.select(db.trackSources).get();
    final s1 = sources.firstWhere(
      (s) => s.trackId == 1 && s.externalId == 'abc',
    );
    expect(s1.originKind, 'plugin');
    expect(s1.pluginId, 'pm.kugou');
    expect(s1.sourceKey, 'kg');
    expect(s1.originKey, 'kg:abc');
    expect(s1.payloadJson, '{"id":"abc","platform":"kugou"}');
    expect(s1.priority, 0);
    expect(s1.qualityScore, greaterThan(0), reason: '由旧档位推导质量分');
    expect(s1.addedAt, 500);

    // 无 sourceKey 的来源：originKey 回落 pluginId:id，并补占位插件行。
    final s2 = sources.firstWhere((s) => s.externalId == 'ghost-1');
    expect(s2.originKind, 'plugin');
    expect(s2.pluginId, 'pm.ghost');
    expect(s2.originKey, 'pm.ghost:ghost-1');
    final ghost = await (db.select(
      db.plugins,
    )..where((p) => p.id.equals('pm.ghost'))).getSingle();
    expect(
      isPlaceholderPluginPayload(
        jsonDecode(ghost.payload) as Map<String, dynamic>,
      ),
      isTrue,
    );
    expect(ghost.position, greaterThan(0), reason: '占位行排在真实插件之后');

    // 旧本地来源 → file 来源：指向默认文件源 + files 行。
    final s3 = sources.firstWhere((s) => s.originKind == 'file');
    expect(s3.trackId, 2);
    expect(s3.pluginId, isNull);
    expect(s3.fileSourceId, isNotNull);
    expect(s3.fileId, isNotNull);
    expect(s3.originKey, 'local:/music/七里香.flac');
    expect(s3.payloadJson, '{}');
    final file = await db.select(db.files).getSingle();
    expect(file.path, '/music/七里香.flac');
    final fileSource = await db.select(db.fileSources).getSingle();
    expect(fileSource.kind, 'local');

    // 读回后的兼容语义：本地来源仍是 pluginId=local、id=path。
    final loaded2 = await TrackLibraryRepository(db).loadTrack(2);
    final local = loaded2!.sourceOfPlugin(kLocalPluginId)!;
    expect(local.id, '/music/七里香.flac');
    expect(local.identity, 'local:/music/七里香.flac');

    // ---- 档位 ----
    final variants = await db.select(db.trackVariants).get();
    final v1 = variants.where((v) => v.sourceId == s1.id).toList();
    expect(v1.map((v) => v.qualityKey).toSet(), {kQuality320k, kQualityFlac});
    expect(v1.firstWhere((v) => v.qualityKey == kQualityFlac).format, 'flac');

    // ---- 搜索键重算 ----
    final searchRow = await (db.select(
      db.trackSearchKeys,
    )..where((k) => k.trackId.equals(1))).getSingle();
    expect(searchRow.titleKey, isNot('old-key'));
    expect(searchRow.titleKey, contains('晴天'));
    expect(searchRow.durationMs, 269000);

    // ---- 收藏与历史聚合 ----
    final state = await (db.select(
      db.trackUserState,
    )..where((s) => s.trackId.equals(1))).getSingle();
    expect(state.loved, isTrue);
    expect(state.favoritePosition, 0);
    expect(state.playCount, 2);
    expect(state.lastPlayedAt, 2000);

    final history = await db.select(db.playHistory).get();
    expect(history.length, 2);
    expect(history.map((h) => h.trackId).toSet(), {1});

    // ---- 队列与游标 ----
    final queue = await (db.select(
      db.playbackQueueItems,
    )..orderBy([(r) => OrderingTerm.asc(r.position)])).get();
    expect(queue.length, 2, reason: '损坏 JSON 应跳过');
    expect(queue[0].trackId, 1);
    expect(queue[0].trackJson, isNull);
    expect(queue[1].trackId, isNull);
    expect(queue[1].trackJson, contains('未入库'));
    final cursor = await db.select(db.playbackCursors).getSingle();
    expect(cursor.queueIndex, 1);
    expect(cursor.positionMs, 1234);
    expect(cursor.mode, 'singleLoop');

    // ---- 旧表清理 ----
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
      'favorites',
      'playback_queue',
    ]) {
      final exists = await db
          .customSelect(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            variables: [Variable.withString(legacy)],
          )
          .get();
      expect(exists, isEmpty, reason: '旧表 $legacy 应已删除');
    }
  });

  test('snapshots(kind=playback) 回落迁移：无队列表时从旧快照建队列与游标', () async {
    final db = openV6With((db) {
      exec(
        db,
        'INSERT INTO tracks(id, title, artists, album, artwork, genre, '
        'release_date, duration_ms, created_at, updated_at) '
        "VALUES (1, '晴天', '[\"周杰伦\"]', '', '', '', '', 1000, 1, 1)",
      );
      exec(db, 'INSERT INTO snapshots(kind, payload) VALUES (?, ?)', [
        'playback',
        '{"schemaVersion":2,"queue":[{"id":1,"title":"晴天",'
            '"trackSources":[{"id":"a","pluginId":"pm.kugou"}]},'
            '{"id":null,"title":"未入库","trackSources":[{"id":"b",'
            '"pluginId":"pm.kugou"}]}],"index":1,"mode":"listLoop",'
            '"positionMs":500,"durationMs":3000}',
      ]);
    });
    addTearDown(db.close);

    final queue = await (db.select(
      db.playbackQueueItems,
    )..orderBy([(r) => OrderingTerm.asc(r.position)])).get();
    expect(queue.length, 2);
    expect(queue[0].trackId, 1);
    expect(queue[1].trackId, isNull);
    expect(queue[1].trackJson, contains('未入库'));
    final cursor = await db.select(db.playbackCursors).getSingle();
    expect(cursor.queueIndex, 1);
    expect(cursor.positionMs, 500);
    expect(cursor.durationMs, 3000);
  });

  test('队列里引用了已删除曲目的 id：置空 id 保留 track_json，不写悬空外键', () async {
    final db = openV6With((db) {
      exec(
        db,
        'INSERT INTO playback_queue(position, track_json) VALUES (0, ?)',
        [
          '{"id":99,"title":"已删曲目","trackSources":[{"id":"z",'
              '"pluginId":"pm.kugou"}]}',
        ],
      );
      exec(
        db,
        'INSERT INTO playback_cursors(id, queue_index, position_ms, duration_ms, '
        'mode) VALUES (1, 0, 0, NULL, ?)',
        ['listLoop'],
      );
    });
    addTearDown(db.close);

    final row = await db.select(db.playbackQueueItems).getSingle();
    expect(row.trackId, isNull);
    expect(row.trackJson, isNotNull);
    expect(row.trackJson, isNot(contains('"id":99')));
    expect(row.trackJson, contains('已删曲目'));
  });

  test('v7 形态 + user_version=6 重开：跳过迁移，数据原样保留', () async {
    final dir = await Directory.systemTemp.createTemp('pomelo_mig_reentry');
    addTearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final file = File('${dir.path}/library.sqlite');

    // 1) 建 v6 文件库并设 user_version=6，打开触发 v6 → v7。
    var seeded = false;
    final db = LibraryDatabase(
      NativeDatabase(
        file,
        setup: (dynamic raw) {
          if (seeded) return;
          seeded = true;
          raw.execute('PRAGMA foreign_keys = ON');
          for (final sql in v6Schema) {
            raw.execute(sql);
          }
          raw.execute(
            'INSERT INTO tracks(id, title, artists, album, artwork, genre, '
            "release_date, duration_ms, created_at, updated_at) VALUES (1, "
            "'晴天', '[\"周杰伦\"]', '', '', '', '', 1000, 1, 1)",
          );
          raw.userVersion = 6;
        },
      ),
    );
    final migrated = await db.select(db.tracks).get();
    expect(migrated.single.uid, isNotEmpty);
    final uidBefore = migrated.single.uid;

    // 2) 模拟「迁移事务已提交，但 user_version 未写入」：拨回 6 后重开。
    await db.customStatement('PRAGMA user_version = 6');
    await db.close();

    final reopened = LibraryDatabase(NativeDatabase(file));
    addTearDown(reopened.close);
    final tracks = await reopened.select(reopened.tracks).get();
    expect(tracks.single.uid, uidBefore, reason: '重入不应重建曲目');
    expect(tracks.single.title, '晴天');
    final hasLegacy = await reopened
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'tracks_v6'",
        )
        .get();
    expect(hasLegacy, isEmpty, reason: '已是 v7 形态时不应再建 tracks_v6');
  });
}
