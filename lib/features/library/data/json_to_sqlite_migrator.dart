import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/storage/json_file_store.dart';
import '../../plugins/compat/track_adapter.dart';
import '../../plugins/compat/track_matcher.dart';
import '../../plugins/domain/plugin_record.dart';
import 'database.dart';

/// 迁移结果，供启动日志与 UI 提示使用。
class MigrationResult {
  const MigrationResult({
    this.ran = false,
    this.favorites = 0,
    this.history = 0,
    this.plugins = 0,
    this.playback = false,
    this.skipped = false,
  });

  /// 本次是否真的执行了迁移。
  final bool ran;

  /// 是否因为已迁移过而跳过。
  final bool skipped;

  final int favorites;
  final int history;
  final int plugins;

  /// 播放快照是否迁移成功。
  final bool playback;

  int get total => favorites + history + plugins;

  @override
  String toString() =>
      'MigrationResult(ran=$ran, skipped=$skipped, favorites=$favorites, '
      'history=$history, plugins=$plugins, playback=$playback)';
}

/// 把旧 JSON 数据一次性迁入 SQLite。
///
/// 设计约束（见 `docs/local-library-plan.md` §10）：
/// 1. 幂等：`meta(key='migrated_from_json')` 已存在则直接跳过；
/// 2. 走**现有解析函数**（`trackFromStored` / `PluginRecord.fromJson`），
///    不重写一套，否则 `trackFromLegacy` 那类老数据兼容会漏；
/// 3. 单事务批量写入；
/// 4. **不删原文件**，改名为 `*.migrated-v1`，用户可能回退 App 版本；
/// 5. 旧 JSON 里的 `identity` 直接忽略：`pluginId` / `sourceKey` / `id`
///    足以还原，按新规则重算。
class JsonToSqliteMigrator {
  JsonToSqliteMigrator(this._db, {required this.appSupportDir});

  final LibraryDatabase _db;
  final Directory appSupportDir;

  static const String _markerKey = 'migrated_from_json';

  /// 迁移标记版本；结构再变时递增。
  static const String _markerValue = '1';

  File _file(String relative) => File(p.join(appSupportDir.path, relative));

  Future<MigrationResult> run() async {
    final done = await (_db.select(
      _db.meta,
    )..where((m) => m.key.equals(_markerKey))).getSingleOrNull();
    if (done != null) {
      return const MigrationResult(skipped: true);
    }

    final favorites = await _readList(_file('favorites.json'));
    final history = await _readList(_file('history.json'));
    final plugins = await _readList(_file('plugins/plugins.json'));
    final playback = await _readSnapshot(_file('playback_state.json'));

    var favoriteCount = 0;
    var historyCount = 0;
    var pluginCount = 0;
    var playbackOk = false;

    await _db.transaction(() async {
      favoriteCount = await _importTracks(favorites, kind: 'favorite');
      historyCount = await _importTracks(history, kind: 'history');
      pluginCount = await _importPlugins(plugins);
      if (playback != null) {
        await _db
            .into(_db.snapshots)
            .insertOnConflictUpdate(
              SnapshotsCompanion.insert(kind: 'playback', payload: playback),
            );
        playbackOk = true;
      }
      await _db
          .into(_db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(key: _markerKey, value: _markerValue),
          );
    });

    // 迁移完成后再改名留档；失败不影响已写入的数据（标记已落库）。
    //
    // 只归档「已彻底搬进库、运行时不再读」的收藏与历史。
    // plugins.json / playback_state.json **不归档**：这两份数据虽然也会写进
    // 库，但保留文件名可以让回退旧版本的用户还能读到自己的插件与播放上下文
    // （见 docs/pitfalls.md §13，曾因归档导致升级后插件列表整批消失）。
    await _archive(['favorites.json', 'history.json']);

    final result = MigrationResult(
      ran: true,
      favorites: favoriteCount,
      history: historyCount,
      plugins: pluginCount,
      playback: playbackOk,
    );
    AppLogger.instance.info(
      LogModule.storage,
      '本地数据已迁移到 SQLite',
      fields: {
        'favorites': '$favoriteCount',
        'history': '$historyCount',
        'plugins': '$pluginCount',
        'playback': '$playbackOk',
      },
    );
    return result;
  }

  /// 读一个 JSON 列表。
  ///
  /// 兼容三种形态：
  /// - 裸数组（最老的历史数据）；
  /// - `{items: [...]}`（`LibraryStore` 写入的收藏/历史格式）；
  /// - `{schemaVersion, items: [...]}`（`JsonFileStore` 已剥外层 data，
  ///   所以这里实际只会看到 `{items: [...]}`，但保留兼容以防旧路径）。
  Future<List<Map<String, dynamic>>> _readList(File file) async {
    final raw = await JsonFileStore(file).read();
    final List<dynamic>? list;
    if (raw is List) {
      list = raw;
    } else if (raw is Map && raw['items'] is List) {
      list = raw['items'] as List;
    } else {
      list = null;
    }
    if (list == null) return const [];
    return [
      for (final item in list)
        if (item is Map)
          <String, dynamic>{
            for (final entry in item.entries) '${entry.key}': entry.value,
          },
    ];
  }

  /// 读播放快照原始 JSON（不解析结构，交给现有 `PlaybackSnapshot.fromJson`）。
  Future<String?> _readSnapshot(File file) async {
    final raw = await JsonFileStore(file).read();
    if (raw is! Map) return null;
    return jsonEncode(<String, dynamic>{
      for (final entry in raw.entries) '${entry.key}': entry.value,
    });
  }

  Future<int> _importTracks(
    List<Map<String, dynamic>> entries, {
    required String kind,
  }) async {
    var position = 0;
    for (final entry in entries) {
      final Track track;
      try {
        track = trackFromStored(entry);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '迁移时跳过无法解析的曲目',
          fields: {'kind': describeError(e)},
          exception: e,
        );
        continue;
      }
      if (track.trackSources.isEmpty || track.id.isEmpty) continue;

      final trackId = await _insertTrack(track);
      if (trackId == null) continue;

      await _db
          .into(_db.libraryEntries)
          .insertOnConflictUpdate(
            LibraryEntriesCompanion.insert(
              kind: kind,
              trackId: trackId,
              position: position,
            ),
          );
      position++;
    }
    return position;
  }

  /// 直接插入 Track 与来源；迁移不走向上的入库匹配流程——
  /// 旧数据已经去重过，重跑匹配反而可能改变既有收藏。
  Future<int?> _insertTrack(Track track) async {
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
    await _writeSearchKeys(id, track);
    return id;
  }

  /// 写归一化匹配键。
  ///
  /// 入库的模糊匹配靠 `track_search_keys` 做候选裁剪，这张表没写就等于
  /// 该曲目在「跨插件同曲」判定里永远缺席——迁移过来的收藏与历史将无法
  /// 与新搜索到的同曲合并，用户会看到同一首歌两份记录。
  Future<void> _writeSearchKeys(int trackId, Track track) async {
    final keys = computeMatchKeys(title: track.title, artists: track.artists);
    await _db
        .into(_db.trackSearchKeys)
        .insertOnConflictUpdate(
          TrackSearchKeysCompanion.insert(
            trackId: Value(trackId),
            titleKey: keys.titleKey,
            artistKey: keys.artistKey,
            titleFirstChar: keys.titleFirstChar,
            durationMs: Value(track.duration?.inMilliseconds),
            versionTag: Value(keys.versionTag),
          ),
        );
  }

  Future<int> _importPlugins(List<Map<String, dynamic>> entries) async {
    var count = 0;
    for (final entry in entries) {
      try {
        final record = PluginRecord.fromJson(entry);
        await _db
            .into(_db.plugins)
            .insertOnConflictUpdate(
              PluginsCompanion.insert(
                id: record.id,
                payload: jsonEncode(record.toJson()),
                enabled: Value(record.enabled),
              ),
            );
        count++;
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.plugin,
          '迁移时跳过损坏的插件记录',
          fields: {'kind': describeError(e)},
          exception: e,
        );
      }
    }
    return count;
  }

  /// 把已迁移的 JSON 改名为 `*.migrated-v1` 留档（不删除）。
  Future<void> _archive(List<String> relatives) async {
    for (final relative in relatives) {
      final file = _file(relative);
      if (!await file.exists()) continue;
      final target = File('${file.path}.migrated-v1');
      try {
        if (await target.exists()) await target.delete();
        await file.rename(target.path);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '迁移后归档旧文件失败（不影响数据）',
          fields: {'file': relative, 'kind': describeError(e)},
        );
      }
    }
  }
}
