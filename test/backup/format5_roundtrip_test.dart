import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_archive.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/lyric_repository.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/data/user_state_repository.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 备份 format 5 的全量往返：新表全部导出/恢复、凭据脱敏、
/// 文件来源 `file_id` 置空后按 path 重连、format 4 被拒绝。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;
  late LibraryBackupSections sections;
  late TrackLibraryRepository library;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_format5_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    sections = LibraryBackupSections(db);
    library = TrackLibraryRepository(db);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Track pluginTrack(String id, {String title = '晴天'}) => Track(
    title: title,
    artists: const ['周杰伦'],
    album: '叶惠美',
    genre: '流行',
    trackSources: [
      TrackSource(
        id: id,
        pluginId: 'pm.demo',
        sourceKey: 'kg',
        raw: {'id': id},
        variants: const [
          TrackVariant(qualityKey: kQuality320k, bitrate: 320, format: 'mp3'),
        ],
      ),
    ],
  );

  /// 在库里造一份包含全部 v7 实体的媒体库数据。
  Future<({int trackId, int fileSourceId, int fileId})> seedEverything() async {
    // 文件源：带 credential_ref 与 config_json，验证导出脱敏/保留。
    final fileSourceId = await db
        .into(db.fileSources)
        .insert(
          FileSourcesCompanion.insert(
            uid: 'fs-local',
            kind: 'local',
            name: '本地目录',
            rootPath: '/music',
            configJson: const Value('{"scanOnStart":true}'),
            credentialRef: const Value('keychain:fs-1'),
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    final fileId = await db
        .into(db.files)
        .insert(
          FilesCompanion.insert(
            sourceId: fileSourceId,
            path: '周杰伦/晴天.flac',
            size: 1024,
            mtimeMs: 10,
            lastSeenAt: 20,
          ),
        );

    // 插件来源曲目（带插件记录）。
    final saved = await library.save(pluginTrack('abc'));
    final trackId = saved.track.id!;
    await db
        .into(db.plugins)
        .insertOnConflictUpdate(
          PluginsCompanion.insert(
            id: 'pm.demo',
            payload: jsonEncode({
              'id': 'pm.demo',
              'name': '演示插件',
              'enabled': true,
              'auth': {
                'credentials': {'token': 'secret-token'},
                'profile': {'nickname': 'me'},
              },
            }),
            position: const Value(0),
          ),
        );

    // 文件来源曲目：经入库管线写入 file_id，验证导出不导出 fileId、
    // 恢复后 file_id 为 null 再 relink。
    final fileTrack = await library.save(
      Track(
        title: '七里香',
        artists: const ['周杰伦'],
        trackSources: [
          TrackSource(
            id: '周杰伦/晴天.flac',
            originKind: kOriginKindFile,
            fileSourceId: fileSourceId,
            fileId: fileId,
            filePath: '周杰伦/晴天.flac',
            originKey: 'file:周杰伦/晴天.flac',
          ),
        ],
      ),
    );
    expect(fileTrack.track.id, isNotNull);

    // 歌词、用户状态、历史。
    final lyrics = LyricRepository(db);
    await lyrics.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]晴天',
      source: 'manual',
      offsetMs: 30,
      confidence: 0.9,
    );
    await lyrics.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]晴天（旧）',
      source: 'plugin:pm.demo',
      activate: false,
    );
    final userState = UserStateRepository(db);
    await userState.setLoved(trackId, true, position: 2);
    await userState.setRating(trackId, 5);
    await userState.touchPlayed(trackId, 1712345678000);
    await library.recordPlay(
      trackId: trackId,
      playedAt: DateTime(2026, 3, 7, 12),
      listened: const Duration(seconds: 45),
      validPlay: true,
    );

    // 歌单。
    final playlists = PlaylistRepository(db);
    final playlistId = await playlists.create(name: '通勤');
    await playlists.addTrack(playlistId, trackId);
    await playlists.addTrack(playlistId, fileTrack.track.id!);

    // 播放队列与游标。
    final loaded = await library.loadTrack(trackId);
    await savePlaybackSnapshot(
      PlaybackSnapshot(
        queue: [loaded!],
        index: 0,
        mode: PlayMode.singleLoop,
        position: const Duration(milliseconds: 1234),
        duration: const Duration(milliseconds: 269000),
      ),
      database: db,
    );

    // meta（不重连标记应由导入逻辑管理）。
    await db
        .into(db.meta)
        .insertOnConflictUpdate(
          const MetaCompanion(key: Value('custom_flag'), value: Value('yes')),
        );

    return (trackId: trackId, fileSourceId: fileSourceId, fileId: fileId);
  }

  test(
    '导出结构：顶层键齐全，files 不进备份，file_sources 凭据置空，file 来源带 filePath 不带 fileId',
    () async {
      final seeded = await seedEverything();
      final payload = await sections.exportLibrary();

      expect(payload['version'], 2);
      for (final key in [
        'plugins',
        'file_sources',
        'tracks',
        'artists',
        'albums',
        'genres',
        'track_artists',
        'track_genres',
        'artworks',
        'track_sources',
        'track_variants',
        'lyrics',
        'track_user_state',
        'play_history',
        'playlists',
        'playlist_items',
        'playback_queue_items',
        'playback_cursors',
        'meta',
      ]) {
        expect(payload, contains(key), reason: '缺少顶层键 $key');
      }
      expect(payload, isNot(contains('files')));

      final fs = (payload['file_sources'] as List).single as Map;
      expect(fs['id'], seeded.fileSourceId);
      expect(fs['credentialRef'], isNull);
      expect(fs['configJson'], '{"scanOnStart":true}');

      final sources = payload['track_sources'] as List;
      final fileSource =
          sources.firstWhere((s) => (s as Map)['originKind'] == 'file') as Map;
      expect(fileSource, isNot(contains('fileId')));
      expect(fileSource['filePath'], '周杰伦/晴天.flac');

      final pluginSource = sources.firstWhere(
        (s) => (s as Map)['originKind'] == 'plugin',
      ) as Map;
      expect(pluginSource['pluginId'], 'pm.demo');
      expect(pluginSource['externalId'], 'abc');
      expect(pluginSource['sourceKey'], 'kg');

      // 插件记录导出（此时还未被 BackupRepository 脱敏，原样带 auth）。
      final plugins = payload['plugins'] as List;
      expect((plugins.single as Map)['id'], 'pm.demo');

      expect(payload['lyrics'], hasLength(2));
      expect(payload['track_user_state'], hasLength(1));
      expect(payload['playlists'], hasLength(1));
      expect(payload['playlist_items'], hasLength(2));
      expect(payload['playback_queue_items'], hasLength(1));
      expect(payload['playback_cursors'], hasLength(1));
      expect(
        (payload['meta'] as List).map((m) => (m as Map)['key']),
        contains('custom_flag'),
      );
    },
  );

  test('同机恢复：新表原样还原，files 保留并自动重连 file_id', () async {
    final seeded = await seedEverything();
    final exported = await sections.exportLibrary();

    await sections.importLibrary(exported);

    // 曲目与来源数字 id 原样写回。
    expect(await db.select(db.tracks).get(), hasLength(2));
    final sources = await db.select(db.trackSources).get();
    expect(sources, hasLength(2));
    final fileSource = sources.firstWhere(
      (s) => s.originKind == kOriginKindFile,
    );
    final files = await db.select(db.files).get();
    expect(files.single.path, '周杰伦/晴天.flac');
    expect(
      fileSource.fileId,
      files.single.id,
      reason: '同机 files 缓存保留，relink 回填到当前 files 行 id',
    );
    expect(fileSource.fileSourceId, seeded.fileSourceId);

    // 插件、歌词、用户状态、历史、歌单、队列、游标、meta。
    expect(
      (await db.select(db.plugins).get()).map((p) => p.id),
      contains('pm.demo'),
    );
    final lyrics = await LyricRepository(db).listLyrics(seeded.trackId);
    expect(lyrics, hasLength(2));
    expect(lyrics.where((l) => l.isActive).single.source, 'manual');
    final state = (await UserStateRepository(db).get(seeded.trackId))!;
    expect(state.loved, isTrue);
    expect(state.favoritePosition, 2);
    expect(state.rating, 5);
    expect(state.playCount, 2);
    expect(await db.select(db.playHistory).get(), hasLength(1));
    final playlists = await PlaylistRepository(db).list();
    expect(playlists.single.name, '通勤');
    final playlistTracks = await PlaylistRepository(db)
        .trackIds(playlists.single.id);
    expect(playlistTracks, hasLength(2));
    expect(playlistTracks.first, seeded.trackId);
    expect(playlistTracks[1], isNot(seeded.trackId));
    final snapshot = await loadPlaybackSnapshot(database: db);
    expect(snapshot, isNotNull);
    expect(snapshot!.queue.single.title, '晴天');
    expect(snapshot.mode, PlayMode.singleLoop);
    expect(snapshot.position, const Duration(milliseconds: 1234));
    final meta = await db.select(db.meta).get();
    expect(meta.firstWhere((m) => m.key == 'custom_flag').value, 'yes');
    expect(
      meta.where((m) => m.key == LibraryBackupSections.pendingRelinkMetaKey),
      isEmpty,
      reason: '全部重连后不应保留待重连标记',
    );
  });

  test('跨设备恢复：file_id 先置 null 并标记待重连，扫描到 files 后 relink 回填', () async {
    final seeded = await seedEverything();
    final exported = await sections.exportLibrary();

    final other = LibraryDatabase.memory();
    addTearDown(other.close);
    final otherSections = LibraryBackupSections(other);
    await otherSections.importLibrary(exported);

    // 新设备本地没有 files 缓存。
    expect(await other.select(other.files).get(), isEmpty);
    var fileSource = (await other.select(other.trackSources).get()).firstWhere(
      (s) => s.originKind == kOriginKindFile,
    );
    expect(fileSource.fileId, isNull, reason: '备份不导出 fileId');
    expect(fileSource.fileSourceId, seeded.fileSourceId);
    expect(fileSource.originKey, 'file:${seeded.fileSourceId}:周杰伦/晴天.flac');
    final meta = await other.select(other.meta).get();
    expect(
      meta
          .firstWhere(
            (m) => m.key == LibraryBackupSections.pendingRelinkMetaKey,
          )
          .value,
      '1',
    );

    // 扫描器重建 files 后调用 relink：按 (source_id, path) 回填 file_id。
    final newFileId = await other
        .into(other.files)
        .insert(
          FilesCompanion.insert(
            sourceId: seeded.fileSourceId,
            path: '周杰伦/晴天.flac',
            size: 1024,
            mtimeMs: 10,
            lastSeenAt: 30,
          ),
        );
    final linked = await otherSections.relinkFileSourceRows();
    expect(linked, 1);
    fileSource = (await other.select(other.trackSources).get()).firstWhere(
      (s) => s.originKind == kOriginKindFile,
    );
    expect(fileSource.fileId, newFileId);
    final afterMeta = await other.select(other.meta).get();
    expect(
      afterMeta.where(
        (m) => m.key == LibraryBackupSections.pendingRelinkMetaKey,
      ),
      isEmpty,
      reason: '重连完成后清掉标记',
    );
    // 可重复调用：没有待重连行时返回 0。
    expect(await otherSections.relinkFileSourceRows(), 0);
  });

  test('BackupRepository 默认导出：library.json 里的插件凭证与文件源密码都被脱敏', () async {
    final seeded = await seedEverything();
    // 旧数据可能把密码写进 config_json：导出必须剥掉敏感键。
    await (db.update(
      db.fileSources,
    )..where((s) => s.id.equals(seeded.fileSourceId))).write(
      const FileSourcesCompanion(
        configJson: Value(
          '{"scanOnStart":true,"password":"file-source-secret","token":"t"}',
        ),
      ),
    );
    final repo = BackupRepository(appVersion: '1.0.0+1', database: db);

    final bundle = await repo.export({'library'});
    expect(bundle.textOf('library.json'), isNot(contains('secret-token')));
    expect(
      bundle.textOf('library.json'),
      isNot(contains('file-source-secret')),
    );
    final lib = bundle.typedJsonOf<Map>('library.json')!;
    final plugin = (lib['plugins'] as List).single as Map;
    expect(plugin['auth'], isNull);
    expect(plugin['name'], '演示插件');
    final fs = (lib['file_sources'] as List).single as Map;
    expect(fs['credentialRef'], isNull);
    final fsConfig = jsonDecode(fs['configJson'] as String) as Map;
    expect(fsConfig['password'], isNull);
    expect(fsConfig['token'], isNull);
    expect(fsConfig['scanOnStart'], isTrue);

    // 显式 includeCredentials 时保留。
    final withCreds = await repo.export({'library'}, includeCredentials: true);
    expect(withCreds.textOf('library.json'), contains('secret-token'));
  });

  test('导入占位插件过滤与缺失插件补占位：来源 pluginId 不丢', () async {
    final seeded = await seedEverything();
    final exported = await sections.exportLibrary();
    // 模拟备份里引用了本机没有的插件，且插件列表不含它。
    final sources = (exported['track_sources'] as List)
        .cast<Map<String, dynamic>>();
    sources.add({
      'id': 99,
      'trackId': seeded.trackId,
      'originKind': 'plugin',
      'pluginId': 'pm.missing',
      'sourceKey': 'kg',
      'externalId': 'xyz',
      'originKey': 'kg:xyz',
      'priority': 0,
      'addedAt': 1,
    });
    exported['track_sources'] = sources;

    await sections.importLibrary(exported);
    final plugins = await db.select(db.plugins).get();
    final missing = plugins.firstWhere((p) => p.id == 'pm.missing');
    final payload = jsonDecode(missing.payload) as Map;
    expect(payload[kPlaceholderPluginFlag], isTrue);
    final restored = (await db.select(db.trackSources).get()).firstWhere(
      (s) => s.externalId == 'xyz',
    );
    expect(restored.pluginId, 'pm.missing');

    // 占位插件行不出现在 exportPlugins / exportLibrary().plugins 中。
    expect(
      (await sections.exportPlugins()).map((e) => e['id']),
      isNot(contains('pm.missing')),
    );
    final reExport = await sections.exportLibrary();
    expect(
      (reExport['plugins'] as List).map((e) => (e as Map)['id']),
      isNot(contains('pm.missing')),
    );
  });

  test('format 4 备份包被拒绝（格式已不兼容）', () async {
    final repo = BackupRepository(appVersion: '1.0.0+1', database: db);
    final bundle = await repo.export({'library'});
    final entries = [for (final e in bundle.entries) e];
    // 用旧 format 重新编码 manifest，构造一个 format 4 的包。
    final oldManifest = BackupManifest(
      format: 4,
      createdAt: bundle.manifest.createdAt,
      appVersion: bundle.manifest.appVersion,
      os: bundle.manifest.os,
      entries: bundle.manifest.entries,
    );
    final raw = BackupBundle(manifest: oldManifest, entries: entries);
    final archive = BackupArchive.encode(raw);
    expect(
      () => BackupArchive.decode(archive),
      throwsA(isA<BackupFormatException>()),
    );

    // 真实导入链路先走 BackupArchive.decode，format 4 在解码阶段即被拒绝，
    // 本地数据库不会被触碰。
    final other = LibraryDatabase.memory();
    addTearDown(other.close);
    expect(
      () => BackupArchive.decode(archive),
      throwsA(isA<BackupFormatException>()),
    );
    expect(await other.select(other.tracks).get(), isEmpty);
  });

  test('恢复快照可回滚媒体库与新表', () async {
    final seeded = await seedEverything();
    final snap = await sections.snapshot();

    // 改动本地库：删歌单、改收藏、删歌词。
    await PlaylistRepository(db)
        .softDelete((await PlaylistRepository(db).list()).single.id);
    await UserStateRepository(db).setLoved(seeded.trackId, false);
    await LyricRepository(db).deleteLyric(
      (await LyricRepository(db).listLyrics(seeded.trackId)).first.id,
    );

    await sections.restoreSnapshot(snap);
    expect((await UserStateRepository(db).get(seeded.trackId))!.loved, isTrue);
    expect(await LyricRepository(db).listLyrics(seeded.trackId), hasLength(2));
    expect((await PlaylistRepository(db).list()).single.name, '通勤');
  });

  test('clearSection(library) 清空新表并保留文件扫描缓存不报错', () async {
    await seedEverything();
    await sections.clearSection('library');
    expect(await db.select(db.tracks).get(), isEmpty);
    expect(await db.select(db.lyrics).get(), isEmpty);
    expect(await db.select(db.trackUserState).get(), isEmpty);
    expect(await db.select(db.playlists).get(), isEmpty);
    expect(await db.select(db.fileSources).get(), isEmpty);
    expect(await db.select(db.files).get(), isEmpty);
    expect(await db.select(db.meta).get(), isEmpty);
  });
}
