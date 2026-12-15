import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../plugins/compat/track_adapter.dart';
import '../../plugins/compat/track_matcher.dart';
import '../../library/data/database.dart';
import '../../playback/data/playback_store.dart';

/// 备份用的「section ↔ SQLite」双向转换。
///
/// ## 收藏 / 历史带 `id`
///
/// 导出时每条记录带 `tracks.id`（[BackupTrackRecord.id]）。**这个 id 必须
/// 原样写回**：收藏与历史是 `library_entries.trackId` 外键指向 `tracks`，
/// 跨设备恢复时若重新分配 id，两边的关联就对不上，「多设备共用一个曲库」
/// 这个前提就没了。
///
/// drift 的 `autoIncrement` 列允许显式指定 id 插入（`TracksCompanion.insert(id: ...)`），
/// 插入后 sqlite_sequence 会接在最大值之后，不影响后续自动分配。
///
/// ## 恢复是全量替换
///
/// 恢复某个 kind 时，该 kind 下的条目被完全替换；`tracks` 表按「本次写入的
/// id ∪ 其它 kind 仍引用的 id」保留，其余删除——否则每恢复一次就留一批
/// 再也没人引用的孤儿曲目。
///
/// 为什么不直接把 `.sqlite` 文件塞进备份包：跨平台可移植性差、schema
/// 升级会打架，也违背「备份只含用户数据」的设计。
class LibraryBackupSections {
  LibraryBackupSections(this._db);

  final LibraryDatabase _db;

  static const String favorite = 'favorite';
  static const String history = 'history';

  // ---- 导出 ----

  /// 收藏 / 历史的导出格式：带 id、位置与曲目内容的记录数组。
  ///
  /// 每条的形状：
  /// ```jsonc
  /// {
  ///   "id": 12,                 // tracks 表主键，恢复时原样写回
  ///   "position": 0,            // library_entries.position，决定列表顺序
  ///   "playedAt": 1712345678000,// 仅 history 有
  ///   "track": { ...Track.toJson() }
  /// }
  /// ```
  ///
  /// 旧版本导出的「纯曲目数组」仍能读（见 [importTracks] 的兼容分支）。
  Future<List<Map<String, dynamic>>> exportTracks(String kind) async {
    final entries =
        await (_db.select(_db.libraryEntries)
              ..where((e) => e.kind.equals(kind))
              ..orderBy([(e) => OrderingTerm.asc(e.position)]))
            .get();
    final out = <Map<String, dynamic>>[];
    for (final entry in entries) {
      final track = await _loadTrack(entry.trackId);
      if (track == null) continue;
      out.add({
        'id': entry.trackId,
        'position': entry.position,
        if (entry.playedAt != null) 'playedAt': entry.playedAt,
        'track': trackToJson(track),
      });
    }
    return out;
  }

  /// 收藏 / 历史的条数，供恢复范围弹层显示（「收藏 · 128 首」）。
  Future<int> countTracks(String kind) async {
    final rows = await (_db.select(
      _db.libraryEntries,
    )..where((e) => e.kind.equals(kind))).get();
    return rows.length;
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
  ///
  /// 队列里的曲目**不并入 `tracks` 表**：它是一份自包含的会话状态，
  /// 不是曲库数据。播放到某首时会走正常的入库流程按 identity 精确匹配。
  Future<Map<String, dynamic>?> exportPlayback() async {
    final snapshot = await loadPlaybackSnapshot(database: _db);
    return snapshot?.toJson();
  }

  /// 听歌统计导出：统计桶 + 曲目快照。
  ///
  /// `trackId` 是本地自增主键，跨设备不可直接信任；因此每条被统计引用的
  /// 曲目都附带一份完整快照（含来源 identity），恢复时靠 identity 对齐本地
  /// 曲目，找不到再按备份里的原 id 写回。
  Future<Map<String, dynamic>> exportListeningStats() async {
    final rows =
        await (_db.select(_db.listeningStats)..orderBy([
              (t) => OrderingTerm.asc(t.day),
              (t) => OrderingTerm.asc(t.trackId),
            ]))
            .get();
    final trackIds = {
      for (final r in rows)
        if (r.trackId > 0) r.trackId,
    };
    final tracks = <String, dynamic>{};
    for (final id in trackIds) {
      final track = await _loadTrack(id);
      if (track == null) continue;
      tracks['$id'] = trackToJson(track);
    }
    return {
      'version': 1,
      'entries': [
        for (final r in rows)
          {
            'day': r.day,
            'trackId': r.trackId,
            'plays': r.plays,
            'playedMs': r.playedMs,
            if (r.lastPlayedAt != null) 'lastPlayedAt': r.lastPlayedAt,
          },
      ],
      'tracks': tracks,
    };
  }

  // ---- 导入 ----

  /// 全量替换收藏 / 历史。
  ///
  /// 步骤（单个事务）：
  /// 1. 解析备份条目，得到 `[(原 id, Track, position, playedAt)]`
  /// 2. 删掉本 kind 下所有 `library_entries`
  /// 3. 按原 id 写回 `tracks` / `track_sources` / `track_variants` / `track_search_keys`
  /// 4. 写回 `library_entries`（带 position 与 playedAt）
  /// 5. 清理不再被任何 kind 引用的孤儿曲目
  ///
  /// [otherKindKept] 为 true 表示另一个 kind（收藏↔历史）这次**不恢复**，
  /// 它引用的曲目必须保留。这个判断决定了第 5 步删多少——删多了会把
  /// 用户没要求恢复的那部分曲库清空。
  ///
  /// 返回实际写入的条数。
  /// 全量替换收藏 / 历史。
  ///
  /// **两个 kind 必须在同一个事务里一起恢复**：它们共享 `tracks` 表，且备份
  /// 里同一条曲目会在两份数据里以相同 id 出现。分开两次恢复时，第二次会把
  /// 第一次写好的行当成「已被占用的本地数据」，于是让位给自动分配——同一首
  /// 歌就变成了两行。合在一个事务里，共享同一个「本轮已写入」集合，就能
  /// 正确复用。
  ///
  /// [favorites] / [history] 为 null 表示该 kind 这次不恢复，保持本地原样。
  Future<void> importLibrary({
    required List<dynamic>? favorites,
    required List<dynamic>? history,
  }) async {
    final favRecords = favorites == null ? null : _parseTrackEntries(favorites);
    final histRecords = history == null ? null : _parseTrackEntries(history);
    if (favRecords == null && histRecords == null) return;

    await _db.transaction(() async {
      // 本轮写入的所有 id：只有这些允许被第二个 kind 复用。
      final writtenThisRun = <int>{};

      for (final (kind, records) in <(String, List<_TrackRecord>?)>[
        (LibraryBackupSections.favorite, favRecords),
        (LibraryBackupSections.history, histRecords),
      ]) {
        if (records == null) continue;
        await (_db.delete(
          _db.libraryEntries,
        )..where((e) => e.kind.equals(kind))).go();
        var position = 0;
        for (final rec in records) {
          final trackId = await _insertTrackWithId(
            rec.track,
            rec.id,
            writtenThisRun,
          );
          await _db
              .into(_db.libraryEntries)
              .insert(
                LibraryEntriesCompanion.insert(
                  kind: kind,
                  trackId: trackId,
                  position: position,
                  playedAt: Value(rec.playedAt),
                ),
              );
          writtenThisRun.add(trackId);
          position++;
        }
      }

      // 没被恢复的 kind 仍引用着它的曲目，必须保留。
      final keptKinds = <String>{
        if (favRecords == null) LibraryBackupSections.favorite,
        if (histRecords == null) LibraryBackupSections.history,
      };
      await _pruneOrphanTracks(keepIds: writtenThisRun, keepKinds: keptKinds);
    });
  }

  /// 覆盖插件记录。
  ///
  /// 按数组顺序写 `position`：备份里的排列就是用户当时看到的顺序。
  ///
  /// **必须在事务里**：先删后插，中间任何一条失败（payload 含不可序列化
  /// 的值、磁盘错误）都会让用户的插件列表停在一个空壳或半套状态。放进
  /// 事务后失败即整体回滚，旧列表原样保留。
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

  /// 覆盖听歌统计。
  ///
  /// 全量替换 `listening_stats`。备份里的 `trackId` 通过曲目快照对齐到
  /// 本地 id：先在本地按 `identity` 找已有曲目，找不到再写入快照曲目；
  /// 仍无法对齐的条目归到 `trackId = 0`（只保留总时长，不误挂到别的曲目）。
  /// 多条记录对齐到同一本地曲目时按 `day + trackId` 合并累加。
  Future<void> importListeningStats(Map<String, dynamic> payload) async {
    final rawEntries = payload['entries'];
    if (rawEntries is! List) {
      throw const FormatException('听歌统计备份缺少 entries 列表');
    }
    final rawTracks = payload['tracks'];
    final trackMap = rawTracks is Map
        ? <String, dynamic>{
            for (final e in rawTracks.entries) '${e.key}': e.value,
          }
        : const <String, dynamic>{};

    await _db.transaction(() async {
      // 1. 对齐曲目快照 → 本地 trackId。
      final idMap = <int, int>{};
      for (final entry in trackMap.entries) {
        final oldId = int.tryParse(entry.key);
        if (oldId == null || oldId <= 0) continue;
        final raw = entry.value;
        if (raw is! Map) continue;
        final Track track;
        try {
          track = trackFromStored(
            Map<String, dynamic>.from(raw.cast<dynamic, dynamic>()),
          );
        } catch (_) {
          continue;
        }
        final existingId = await _findTrackIdByIdentity(track);
        if (existingId != null) {
          idMap[oldId] = existingId;
          continue;
        }
        final writtenId = await _insertTrackWithId(track, oldId, <int>{});
        idMap[oldId] = writtenId;
      }

      // 2. 解析统计桶并按对齐后的 id 合并。
      final merged = <String, _StatsEntry>{};
      for (final item in rawEntries) {
        if (item is! Map) continue;
        final map = <String, dynamic>{
          for (final e in item.entries) '${e.key}': e.value,
        };
        final day = '${map['day'] ?? ''}';
        if (day.isEmpty) continue;
        final oldTrackId = int.tryParse('${map['trackId'] ?? 0}') ?? 0;
        final trackId = oldTrackId > 0 ? (idMap[oldTrackId] ?? 0) : 0;
        final plays = (map['plays'] as num?)?.toInt() ?? 0;
        final playedMs = (map['playedMs'] as num?)?.toInt() ?? 0;
        if (plays <= 0 && playedMs <= 0) continue;
        final lastPlayedAt = (map['lastPlayedAt'] as num?)?.toInt();
        final key = '$day|$trackId';
        final prev = merged[key];
        if (prev == null) {
          merged[key] = _StatsEntry(
            day: day,
            trackId: trackId,
            plays: plays,
            playedMs: playedMs,
            lastPlayedAt: lastPlayedAt,
          );
        } else {
          final prevAt = prev.lastPlayedAt;
          final nextAt = lastPlayedAt == null
              ? prevAt
              : (prevAt == null || lastPlayedAt > prevAt)
              ? lastPlayedAt
              : prevAt;
          merged[key] = _StatsEntry(
            day: day,
            trackId: trackId,
            plays: prev.plays + plays,
            playedMs: prev.playedMs + playedMs,
            lastPlayedAt: nextAt,
          );
        }
      }

      // 3. 全量替换。
      await _db.delete(_db.listeningStats).go();
      for (final e in merged.values) {
        await _db
            .into(_db.listeningStats)
            .insert(
              ListeningStatsCompanion.insert(
                day: e.day,
                trackId: Value(e.trackId),
                plays: Value(e.plays),
                playedMs: Value(e.playedMs),
                lastPlayedAt: Value(e.lastPlayedAt),
              ),
            );
      }
    });
  }

  /// 按来源 identity 在本地找已有曲目（与入库精确匹配同规则）。
  Future<int?> _findTrackIdByIdentity(Track track) async {
    for (final source in track.trackSources) {
      if (source.id.isEmpty) continue;
      final key = source.sourceKey;
      final query = _db.select(_db.trackSources);
      if (key != null && key.isNotEmpty) {
        query.where(
          (t) => t.sourceKey.equals(key) & t.sourceId.equals(source.id),
        );
      } else {
        final pluginId = source.pluginId ?? '';
        if (pluginId.isEmpty) continue;
        query.where(
          (t) => t.pluginId.equals(pluginId) & t.sourceId.equals(source.id),
        );
      }
      query
        ..orderBy([(t) => OrderingTerm.asc(t.id)])
        ..limit(1);
      final rows = await query.get();
      if (rows.isNotEmpty) return rows.first.trackId;
    }
    return null;
  }

  // ---- 快照（恢复前的回滚点） ----

  /// 把当前各库内 section 导出成一份 JSON，作为恢复失败时的回滚点。
  Future<Map<String, dynamic>> snapshot() async => {
    'favorites': await exportTracks(favorite),
    'history': await exportTracks(history),
    'plugins': await exportPlugins(),
    'playback': await exportPlayback(),
    'stats': await exportListeningStats(),
  };

  /// 用快照覆盖回库（尽力而为，逐项 try）。
  ///
  /// 收藏与历史一起恢复（两者共享 `tracks` 表，见 [importLibrary]）。
  ///
  /// [only] 限定这次要回滚的 section（`favorite` / `history` / `plugins` /
  /// `playback`）。为 null 表示全部——启动前的整份回滚用这个。
  /// **部分恢复失败时务必传具体集合**：不传会把用户已经成功恢复的其它
  /// section 一并退回旧状态。
  Future<void> restoreSnapshot(
    Map<String, dynamic> snapshot, {
    Set<String>? only,
  }) async {
    bool wanted(String key) => only == null || only.contains(key);

    final favorites = snapshot['favorites'];
    final historyEntries = snapshot['history'];
    // 收藏与历史共享 tracks 表，只要其中一个要回滚就一起走 importLibrary，
    // 否则另一个 kind 的曲目会被当成孤儿删掉。
    if (wanted(favorite) || wanted(history)) {
      if (favorites is List || historyEntries is List) {
        await _tryRestore(
          () => importLibrary(
            favorites: favorites is List ? favorites : null,
            history: historyEntries is List ? historyEntries : null,
          ),
        );
      }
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
    final stats = snapshot['stats'];
    if (wanted('stats') && stats is Map) {
      await _tryRestore(
        () => importListeningStats(Map<String, dynamic>.from(stats)),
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

  /// 解析备份里的条目，兼容两种形状：
  /// - 新版：`{id, position, playedAt, track}`
  /// - 旧版：纯曲目对象（无 id / position，恢复时自动分配）
  List<_TrackRecord> _parseTrackEntries(List<dynamic> entries) {
    final out = <_TrackRecord>[];
    var fallbackPosition = 0;
    for (final item in entries) {
      if (item is! Map) continue;
      final map = <String, dynamic>{
        for (final e in item.entries) '${e.key}': e.value,
      };
      final wrapped = map['track'];
      final trackMap = wrapped is Map
          ? <String, dynamic>{
              for (final e in wrapped.entries) '${e.key}': e.value,
            }
          : map;
      final Track track;
      try {
        track = trackFromStored(trackMap);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '恢复曲目时跳过一条无法解析的记录',
          fields: {'kind': describeError(e)},
        );
        continue;
      }
      if (track.id.isEmpty) continue;
      final rawId = map['id'];
      final id = rawId is int ? rawId : int.tryParse('$rawId');
      final rawPos = map['position'];
      final position = rawPos is int
          ? rawPos
          : int.tryParse('$rawPos') ?? fallbackPosition;
      fallbackPosition = position + 1;
      final rawPlayedAt = map['playedAt'];
      final playedAt = rawPlayedAt is int
          ? rawPlayedAt
          : int.tryParse('$rawPlayedAt');
      out.add(
        _TrackRecord(
          id: id,
          position: position,
          playedAt: playedAt,
          track: track,
        ),
      );
    }
    return out;
  }

  /// 写入曲目并尽量沿用备份里的 id。
  ///
  /// [preferredId] 为 null（旧格式备份）或该 id 已被占用时，退化为自动分配。
  ///
  /// 「已被占用」的两种情况：
  /// - 同时恢复收藏与历史，两份备份里出现同一个 id —— 正常导出不会，
  ///   因为两条记录指向同一行曲目，导出的 id 本来就相同；这种情况**应当
  ///   复用**已写入的那一行，而不是另建一份（否则又变成重复曲目）。
  /// - 只恢复一个 kind，而另一个 kind 的本地数据恰好占着同一个 id ——
  ///   这种情况**必须让位**：复用会让收藏指向别人的曲目，覆盖会毁掉
  ///   对方的数据。退化为自动分配新 id。
  ///
  /// [writtenThisRun] 记录本次恢复已写入的 id：只有这些才允许复用。
  Future<int> _insertTrackWithId(
    Track track,
    int? preferredId,
    Set<int> writtenThisRun,
  ) async {
    if (preferredId != null) {
      final taken = await (_db.select(
        _db.tracks,
      )..where((t) => t.id.equals(preferredId))).getSingleOrNull();
      if (taken != null) {
        // 本轮刚写进去的：同一条曲目被另一个 kind 再次引用，复用。
        if (writtenThisRun.contains(preferredId)) return preferredId;
        // 本轮没写过却被占用：是本地别的数据，不能碰，让位给自动分配。
      } else {
        final now = DateTime.now().millisecondsSinceEpoch;
        await _db
            .into(_db.tracks)
            .insert(
              TracksCompanion.insert(
                id: Value(preferredId),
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
        await _insertSourcesAndVariants(preferredId, track);
        await _refreshSearchKeys(preferredId, track);
        return preferredId;
      }
    }
    // 没有可复用的 id：正常插入，让 sqlite 分配。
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
    await _insertSourcesAndVariants(id, track);
    await _refreshSearchKeys(id, track);
    return id;
  }

  Future<void> _insertSourcesAndVariants(int trackId, Track track) async {
    var priority = 0;
    for (final source in track.trackSources) {
      final sourcePk = await _db
          .into(_db.trackSources)
          .insert(
            TrackSourcesCompanion.insert(
              trackId: trackId,
              pluginId: source.pluginId ?? '',
              sourceKey: Value(source.sourceKey),
              sourceId: source.id,
              raw: Value(jsonEncode(source.raw)),
              matchKind: const Value('exact'),
              priority: Value(priority),
              createdAt: DateTime.now().millisecondsSinceEpoch,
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
  }

  /// 写归一化匹配键。库里靠它做模糊匹配，漏写会让恢复后的曲目搜不到。
  Future<void> _refreshSearchKeys(int trackId, Track track) async {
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

  /// 删除不再被任何 `library_entries` 引用的曲目。
  ///
  /// [keepIds] 是本次写入的 id；[keepOtherKind] 非空时，那个 kind 引用的
  /// 曲目也算保留（用户没要求恢复它，不能连带删掉）。
  ///
  /// **外键级联没有开启**（数据库连接没设 `PRAGMA foreign_keys=ON`），
  /// 所以 `track_sources` / `track_variants` / `track_search_keys` 必须
  /// 手动按顺序删，否则会留下指向已删曲目的残行。
  Future<void> _pruneOrphanTracks({
    required Set<int> keepIds,
    required Set<String> keepKinds,
  }) async {
    // 判断「谁还被引用」要**以库里的实际状态为准**：没被恢复的 kind 仍持有
    // 原来的引用，那些曲目必须保留。
    final entries = await _db.select(_db.libraryEntries).get();
    final keep = <int>{...keepIds};
    for (final row in entries) {
      if (keepKinds.contains(row.kind)) keep.add(row.trackId);
    }
    // 听歌统计引用着的曲目同样不能删：删了统计就断链，Top 曲目少一首，
    // 之后同 id 被新曲目占用还会张冠李戴。
    final statRows = await (_db.select(
      _db.listeningStats,
    )..where((t) => t.trackId.isBiggerThanValue(0))).get();
    for (final row in statRows) {
      keep.add(row.trackId);
    }

    final allTracks = await _db.select(_db.tracks).get();
    final orphans = [
      for (final row in allTracks)
        if (!keep.contains(row.id)) row.id,
    ];
    if (orphans.isEmpty) return;

    // 按依赖顺序删：variants → sources → search_keys → tracks。
    final sourceRows = await (_db.select(
      _db.trackSources,
    )..where((s) => s.trackId.isIn(orphans))).get();
    final sourcePks = [for (final s in sourceRows) s.id];
    if (sourcePks.isNotEmpty) {
      await (_db.delete(
        _db.trackVariants,
      )..where((v) => v.sourcePk.isIn(sourcePks))).go();
      await (_db.delete(
        _db.trackSources,
      )..where((s) => s.trackId.isIn(orphans))).go();
    }
    await (_db.delete(
      _db.trackSearchKeys,
    )..where((k) => k.trackId.isIn(orphans))).go();
    await (_db.delete(_db.tracks)..where((t) => t.id.isIn(orphans))).go();

    AppLogger.instance.info(
      LogModule.storage,
      '恢复后清理了孤儿曲目',
      fields: {'count': '${orphans.length}'},
    );
  }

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
            raw: _decodeMap(s.raw) ?? const {},
            variants: bySource[s.id] ?? const <TrackVariant>[],
          ),
      ],
    );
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

/// 从备份里解析出的一条收藏/历史记录。
class _TrackRecord {
  const _TrackRecord({
    required this.id,
    required this.position,
    required this.playedAt,
    required this.track,
  });

  /// 备份里记录的 `tracks.id`；旧格式备份为 null。
  final int? id;

  final int position;
  final int? playedAt;
  final Track track;
}

/// 听歌统计恢复时合并用的一行。
class _StatsEntry {
  const _StatsEntry({
    required this.day,
    required this.trackId,
    required this.plays,
    required this.playedMs,
    required this.lastPlayedAt,
  });

  final String day;
  final int trackId;
  final int plays;
  final int playedMs;
  final int? lastPlayedAt;
}
