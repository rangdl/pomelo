import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../plugins/compat/track_adapter.dart';
import '../../plugins/compat/track_matcher.dart';
import '../domain/listening_stats.dart';
import 'database.dart';

/// 入库结果：这次是合并进已有实体，还是新建了一条。
class SaveResult {
  const SaveResult({
    required this.track,
    required this.kind,
    required this.score,
    this.created = false,
  });

  final Track track;

  /// 命中方式：exact / rule / scored / new。
  final MatchKind kind;

  final double score;

  /// 是否新建了 Track（false 表示合并进已有实体）。
  final bool created;
}

/// 本地媒体库：曲目入库与查询。
///
/// 入库流程（见 `docs/local-library-plan.md` §4）：
/// 1. 内存索引（本次会话内，转换即合并）；
/// 2. 精确匹配：`(sourceKey, sourceId)` 或 `(pluginId, sourceId)`；
/// 3. 候选裁剪：归一化标题索引，最多 50 条；
/// 4. 逐条判定：版本否决 → 规则合并 → 打分。
///
/// 整个过程不查全表，一万条数据下候选通常 0~10 条。
class TrackLibraryRepository {
  TrackLibraryRepository(this._db);

  final LibraryDatabase _db;

  /// 内存索引：identity → 本地 trackId。
  ///
  /// 只在本次会话内有效，重启后靠库里的精确匹配重建。它的作用是让同一首
  /// 歌在同一次搜索里被两个插件返回时，UI 不必等入库就合并。
  final Map<String, int> _identityIndex = {};

  // ---- 查询 ----

  /// 按本地 id 读一条完整曲目（含全部来源与档位）。
  Future<Track?> loadTrack(int id) async {
    final row = await (_db.select(
      _db.tracks,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    final sources = await loadSources(id);
    return _toTrack(row, sources);
  }

  /// 读全部来源（含档位），按 priority 升序。
  Future<List<TrackSource>> loadSources(int trackId) async {
    final rows =
        await (_db.select(_db.trackSources)
              ..where((t) => t.trackId.equals(trackId))
              ..orderBy([(t) => OrderingTerm.asc(t.priority)]))
            .get();
    final variants =
        await (_db.select(_db.trackVariants)..where(
              (v) => v.sourcePk.isIn(
                rows.isEmpty ? const <int>[-1] : rows.map((r) => r.id),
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
    return [
      for (final r in rows)
        TrackSource(
          id: r.sourceId,
          pluginId: r.pluginId,
          sourceKey: r.sourceKey,
          raw: rawFromStorage(r.rawPayload),
          variants: bySource[r.id] ?? const <TrackVariant>[],
        ),
    ];
  }

  /// 收藏列表，按 position 升序。
  Future<List<Track>> loadFavorites() async {
    final rows = await (_db.select(
      _db.favorites,
    )..orderBy([(f) => OrderingTerm.asc(f.position)])).get();
    final out = <Track>[];
    for (final row in rows) {
      final track = await loadTrack(row.trackId);
      if (track != null) out.add(track);
    }
    return out;
  }

  /// 历史列表（按曲目去重取最近一次，分页，每页 [limit] 条）。
  Future<List<Track>> loadHistory({int limit = 30, int offset = 0}) async {
    final rows = await _db
        .customSelect(
          'SELECT track_id, MAX(played_at) AS last_played_at '
          'FROM play_history GROUP BY track_id '
          'ORDER BY last_played_at DESC, track_id DESC LIMIT ? OFFSET ?',
          variables: [Variable.withInt(limit), Variable.withInt(offset)],
        )
        .get();
    final out = <Track>[];
    for (final row in rows) {
      final track = await loadTrack(row.read<int>('track_id'));
      if (track != null) out.add(track);
    }
    return out;
  }

  /// 回写一条兜底成功的来源到已有曲目（优先级排在最后）。
  ///
  /// 同插件已有来源时不重复写。
  Future<void> appendFallbackSource(
    int trackId, {
    required String pluginId,
    required String sourceKey,
    required String sourceId,
  }) async {
    if (pluginId.isEmpty || sourceId.isEmpty) return;
    final existing =
        await (_db.select(_db.trackSources)..where(
              (s) => s.trackId.equals(trackId) & s.pluginId.equals(pluginId),
            ))
            .get();
    if (existing.isNotEmpty) return;
    // 优先级要排在该曲目全部来源之后，不能只数同插件行数。
    final total = await (_db.select(
      _db.trackSources,
    )..where((s) => s.trackId.equals(trackId))).get();
    await _insertSource(
      trackId,
      TrackSource(id: sourceId, pluginId: pluginId, sourceKey: sourceKey),
      MatchKind.exact,
      0,
      total.length,
    );
  }

  /// 给曲目追加（或更新）一条本地音乐库来源，返回曲目是否存在。
  ///
  /// 「边听边存」归档成功后调用：本地来源挂在 `track_sources` 末尾，
  /// **不改变首选来源**——`Track.identity` 取自首选来源，收藏键、播放器
  /// `_loadedId`、队列关联都依赖它；如果本地来源抢占首位，同一首歌在归档
  /// 前后的身份就变了，收藏与播放进度会全部对不上。
  ///
  /// 同一曲目已有本地来源时更新其路径（重新归档 / 换音质后文件变了），
  /// 不重复插入。
  Future<bool> attachLocalSource(
    int trackId, {
    required String pluginId,
    required String sourceId,
  }) async {
    if (trackId <= 0 || pluginId.isEmpty || sourceId.isEmpty) return false;
    final track = await loadTrack(trackId);
    if (track == null) return false;
    final rows =
        await (_db.select(_db.trackSources)
              ..where(
                (s) => s.trackId.equals(trackId) & s.pluginId.equals(pluginId),
              )
              ..orderBy([(s) => OrderingTerm.asc(s.priority)]))
            .get();
    if (rows.isNotEmpty) {
      // 已有本地来源：只更新 sourceId（归档文件路径），保留原优先级。
      await (_db.update(_db.trackSources)
            ..where((s) => s.id.equals(rows.first.id)))
          .write(TrackSourcesCompanion(sourceId: Value(sourceId)));
      return true;
    }
    // 排在全部现有来源之后；优先用已有最大 priority + 1，避免手工数据
    // 里 priority 不连续时出现并列。
    final maxPriority = await _db
        .customSelect(
          'SELECT COALESCE(MAX(priority), -1) AS m FROM track_sources '
          'WHERE track_id = ?',
          variables: [Variable.withInt(trackId)],
        )
        .map((r) => r.read<int>('m'))
        .getSingle();
    await _insertSource(
      trackId,
      TrackSource(id: sourceId, pluginId: pluginId),
      MatchKind.exact,
      0,
      maxPriority + 1,
    );
    return true;
  }

  /// 按来源 identity 查本地曲目 id（与入库精确匹配同规则）。
  Future<int?> findTrackIdBySource(TrackSource source) async {
    if (source.id.isEmpty) return null;
    final key = source.sourceKey;
    final query = _db.select(_db.trackSources);
    if (key != null && key.isNotEmpty) {
      query.where(
        (t) => t.sourceKey.equals(key) & t.sourceId.equals(source.id),
      );
    } else {
      final pluginId = source.pluginId ?? '';
      if (pluginId.isEmpty) return null;
      query.where(
        (t) => t.pluginId.equals(pluginId) & t.sourceId.equals(source.id),
      );
    }
    query
      ..orderBy([(t) => OrderingTerm.asc(t.id)])
      ..limit(1);
    final rows = await query.get();
    return rows.isEmpty ? null : rows.first.trackId;
  }

  /// 内存索引里是否已有该 identity。
  int? lookupIdentity(String identity) => _identityIndex[identity];

  // ---- 入库 ----

  /// 入库一首曲目，返回合并后的实体（本地 id）。
  Future<SaveResult> save(Track track) async {
    return _db.transaction(() async => _saveInTransaction(track));
  }

  Future<SaveResult> _saveInTransaction(Track track) async {
    final source = track.primarySource;
    if (source == null) {
      // 没有来源信息：只能按 identity 退化处理，不入库来源。
      throw ArgumentError('曲目没有播放来源，无法入库：${track.title}');
    }

    // ① 内存索引
    final cachedId = _identityIndex[source.identity];
    if (cachedId != null) {
      final existing = await loadTrack(cachedId);
      if (existing != null) {
        // 命中内存索引也要**落库**，不能只返回合并结果：
        // 这次带来的新来源（另一插件的同曲）与补全的展示字段（封面、
        // 时长等）如果只存在于返回值里，UI 看着是对的，重启就没了。
        // 直接复用 _mergeInto，与「精确查库」路径保持同一套写入语义。
        final merged = await _mergeInto(cachedId, track, MatchKind.exact, 1.0);
        return SaveResult(track: merged, kind: MatchKind.exact, score: 1.0);
      }
      _identityIndex.remove(source.identity);
    }

    // ② 精确查库
    final exact = await _findBySource(source);
    if (exact != null) {
      final merged = await _mergeInto(exact, track, MatchKind.exact, 1.0);
      _remember(source.identity, exact);
      return SaveResult(track: merged, kind: MatchKind.exact, score: 1.0);
    }

    // ③ 候选裁剪 + ④ 逐条判定
    final keys = computeMatchKeys(title: track.title, artists: track.artists);
    final candidates = await _candidates(
      titleKey: keys.titleKey,
      firstChar: keys.titleFirstChar,
      duration: track.duration,
    );

    int? bestTrackId;
    MatchResult? bestResult;
    for (final candidateRow in candidates) {
      final candidate = await loadTrack(candidateRow.id);
      if (candidate == null) continue;
      final candidateSource = candidate.primarySource;
      if (candidateSource == null) continue;
      final candidateKeys = computeMatchKeys(
        title: candidate.title,
        artists: candidate.artists,
      );
      final result = matchTracks(
        newKeys: keys,
        newArtists: track.artists,
        newDuration: track.duration,
        newTitle: track.title,
        candidateKeys: candidateKeys,
        candidateArtists: candidate.artists,
        candidateDuration: candidate.duration,
        candidateTitle: candidate.title,
      );
      if (!result.canMerge) continue;
      if (bestResult == null || result.score > bestResult.score) {
        bestResult = result;
        bestTrackId = candidateRow.id;
      }
    }

    if (bestTrackId != null && bestResult != null) {
      final merged = await _mergeInto(
        bestTrackId,
        track,
        bestResult.kind,
        bestResult.score,
      );
      _remember(source.identity, bestTrackId);
      return SaveResult(
        track: merged,
        kind: bestResult.kind,
        score: bestResult.score,
      );
    }

    // ⑤ 新建
    final id = await _insertTrack(track, source, MatchKind.created, 0);
    _remember(source.identity, id);
    final created = await loadTrack(id);
    return SaveResult(
      track: created ?? track.copyWith(id: id),
      kind: MatchKind.created,
      score: 0,
      created: true,
    );
  }

  Future<int?> _findBySource(TrackSource source) async {
    final query = _db.select(_db.trackSources);
    final key = source.sourceKey;
    if (key != null && key.isNotEmpty) {
      query.where(
        (t) => t.sourceKey.equals(key) & t.sourceId.equals(source.id),
      );
    } else {
      final pluginId = source.pluginId ?? '';
      query.where(
        (t) => t.pluginId.equals(pluginId) & t.sourceId.equals(source.id),
      );
    }
    // 同一来源可能被多条曲目引用：共享命名空间下多个插件声明了同一个
    // sourceKey，历史数据里就会留下多条。这里**不能**用 getSingleOrNull——
    // 一旦命中多条会抛 `Bad state: Too many elements`，让整次入库/记历史失败。
    // 按 id 升序取第一条作为归属即可（同一首歌的不同来源版本本来就等价）。
    query
      ..orderBy([(t) => OrderingTerm.asc(t.id)])
      ..limit(1);
    final rows = await query.get();
    return rows.isEmpty ? null : rows.first.trackId;
  }

  /// 候选集：先按归一化标题，命中为空时按「首字 + 时长区间」兜底。
  ///
  /// 上限 50 条，避免任何一个异常数据把候选放大。
  Future<List<TrackRow>> _candidates({
    required String titleKey,
    required String firstChar,
    required Duration? duration,
  }) async {
    if (titleKey.isNotEmpty) {
      final rows = await _queryTracksBySearchKey(
        'SELECT track_id FROM track_search_keys WHERE title_key = ? LIMIT 50',
        [Variable.withString(titleKey)],
      );
      if (rows.isNotEmpty) return rows;
    }

    if (firstChar.isNotEmpty && duration != null) {
      final low = duration.inMilliseconds - 30000;
      final high = duration.inMilliseconds + 30000;
      return _queryTracksBySearchKey(
        'SELECT track_id FROM track_search_keys '
        'WHERE title_first_char = ? AND duration_ms BETWEEN ? AND ? LIMIT 50',
        [
          Variable.withString(firstChar),
          Variable.withInt(low),
          Variable.withInt(high),
        ],
      );
    }
    return const [];
  }

  /// 按派生键查候选曲目 id，再一次性取出整行。
  Future<List<TrackRow>> _queryTracksBySearchKey(
    String sql,
    List<Variable<Object>> variables,
  ) async {
    final ids = await _db
        .customSelect(sql, variables: variables)
        .map((row) => row.read<int>('track_id'))
        .get();
    if (ids.isEmpty) return const [];
    return (_db.select(_db.tracks)..where((t) => t.id.isIn(ids))).get();
  }

  Future<Track> _mergeInto(
    int trackId,
    Track incoming,
    MatchKind kind,
    double score,
  ) async {
    final existing = await loadTrack(trackId);
    if (existing == null) {
      throw StateError('合并目标不存在：$trackId');
    }
    final merged = existing.mergeWith(incoming);
    final now = DateTime.now().millisecondsSinceEpoch;

    // 展示字段只补空，不覆盖已有值。
    await (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
      TracksCompanion(
        title: Value(_preferNonEmpty(existing.title, incoming.title)),
        artists: Value(
          jsonEncode(
            existing.artists.isNotEmpty ? existing.artists : incoming.artists,
          ),
        ),
        album: Value(_preferNonEmpty(existing.album, incoming.album)),
        artwork: Value(_preferNonEmpty(existing.artwork, incoming.artwork)),
        genre: Value(_preferNonEmpty(existing.genre, incoming.genre)),
        releaseDate: Value(
          _preferNonEmpty(existing.releaseDate, incoming.releaseDate),
        ),
        durationMs: Value(
          existing.duration?.inMilliseconds ??
              incoming.duration?.inMilliseconds,
        ),
        updatedAt: Value(now),
      ),
    );

    // 追加这次带来的来源（同 identity 已存在则跳过）。
    // 注意要查库而不是看合并后的内存对象：incoming 的来源本来就在 merged 里，
    // 需要判断的是它是否「已经在库里」。
    final existingIdentities = {
      for (final s in existing.trackSources) s.identity,
    };
    final incomingSource = incoming.primarySource!;
    if (!existingIdentities.contains(incomingSource.identity)) {
      await _insertSource(trackId, incomingSource, kind, score, 1);
    }
    await _refreshSearchKeys(trackId, merged);
    return merged;
  }

  Future<int> _insertTrack(
    Track track,
    TrackSource source,
    MatchKind kind,
    double score,
  ) async {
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
    await _insertSource(id, source, kind, score, 0);
    await _refreshSearchKeys(id, track);
    return id;
  }

  Future<void> _insertSource(
    int trackId,
    TrackSource source,
    MatchKind kind,
    double score,
    int priority,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final sourcePk = await _db
        .into(_db.trackSources)
        .insert(
          TrackSourcesCompanion.insert(
            trackId: trackId,
            pluginId: source.pluginId ?? '',
            sourceKey: Value(source.sourceKey),
            sourceId: source.id,
            rawPayload: Value(rawToStorage(source)),
            matchKind: Value(kind.name),
            matchScore: Value(score),
            priority: Value(priority),
            createdAt: now,
          ),
        );
    // 同一档位只留一条：插件可能重复声明，唯一约束会让整次入库失败。
    final variants = <String, TrackVariant>{
      for (final v in source.variants) v.qualityKey: v,
    }.values.toList(growable: false);
    if (variants.isNotEmpty) {
      await _db.batch((batch) {
        batch.insertAll(_db.trackVariants, [
          for (final v in variants)
            TrackVariantsCompanion.insert(
              sourcePk: sourcePk,
              qualityKey: v.qualityKey,
              bitrate: Value(v.bitrate),
              sampleRate: Value(v.sampleRate),
              bitDepth: Value(v.bitDepth),
              format: Value(v.format),
              available: Value(v.available),
            ),
        ]);
      });
    }
  }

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

  /// 清空某类（收藏 / 历史）。
  /// 切换首选来源：把 [identity] 对应的来源排到最前，并失效相关缓存。
  ///
  /// 返回是否真的发生了切换。切换后播放层需要重新取链（缓存键带来源，
  /// 新旧来源不会互相污染，但音频缓存要按新来源重新生）。
  Future<bool> selectSource(int trackId, String identity) async {
    return _db.transaction(() async {
      final rows =
          await (_db.select(_db.trackSources)
                ..where((s) => s.trackId.equals(trackId))
                ..orderBy([(s) => OrderingTerm.asc(s.priority)]))
              .get();
      if (rows.isEmpty) return false;
      final track = await loadTrack(trackId);
      if (track == null) return false;

      final target = track.trackSources.where((s) => s.identity == identity);
      if (target.isEmpty) return false;
      // 本地音乐库来源不参与「切换首选来源」：它始终追加在末尾，置顶会
      // 改变 Track.identity（与「本地来源不改变 identity」的约定冲突）。
      if (target.any((s) => s.pluginId == kLocalPluginId)) return false;
      if (track.primarySource?.identity == identity) return false;

      // 目标置 0，其余按原顺序顺延。
      final ordered = [
        for (final s in track.trackSources)
          if (s.identity == identity) s,
        for (final s in track.trackSources)
          if (s.identity != identity) s,
      ];
      // source 上的 identity 与库行需要对应：两者排序一致，按下标回写。
      for (var i = 0; i < ordered.length; i++) {
        final index = track.trackSources.indexOf(ordered[i]);
        if (index < 0) continue;
        await (_db.update(_db.trackSources)
              ..where((s) => s.id.equals(rows[index].id)))
            .write(TrackSourcesCompanion(priority: Value(i)));
      }
      return true;
    });
  }

  /// 某条来源在曲目内的序号（供 UI 展示「第 N 个来源」）。
  Future<int?> priorityOf(int trackId, String identity) async {
    final track = await loadTrack(trackId);
    if (track == null) return null;
    final index = track.trackSources.indexWhere((s) => s.identity == identity);
    return index < 0 ? null : index;
  }

  // ---- 收藏 ----

  Future<Track> addFavorite(Track track) async {
    final saved = await save(track);
    final id = saved.track.id;
    if (id == null) return saved.track;
    final existing = await (_db.select(
      _db.favorites,
    )..where((f) => f.trackId.equals(id))).getSingleOrNull();
    if (existing != null) return saved.track;
    final maxPos = await _db
        .customSelect('SELECT COALESCE(MAX(position), -1) AS m FROM favorites')
        .map((r) => r.read<int>('m'))
        .getSingle();
    await _db
        .into(_db.favorites)
        .insert(
          FavoritesCompanion.insert(
            trackId: Value(id),
            position: maxPos + 1,
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
    return saved.track;
  }

  Future<bool> toggleFavorite(Track track) async {
    final id = track.id ?? (await save(track)).track.id;
    if (id == null) return false;
    final existing = await (_db.select(
      _db.favorites,
    )..where((f) => f.trackId.equals(id))).getSingleOrNull();
    if (existing != null) {
      await (_db.delete(
        _db.favorites,
      )..where((f) => f.trackId.equals(id))).go();
      return false;
    }
    await addFavorite(track);
    return true;
  }

  Future<void> removeFavorite(int trackId) async {
    await (_db.delete(
      _db.favorites,
    )..where((f) => f.trackId.equals(trackId))).go();
  }

  Future<void> clearFavorites() async {
    await _db.delete(_db.favorites).go();
  }

  // ---- 播放记录 ----

  /// 记录一次播放：一次播放一行。
  ///
  /// [trackId] 必须是本地媒体库 `tracks.id`；未入库曲目不写记录。
  Future<int?> recordPlay({
    required int trackId,
    required DateTime playedAt,
    required Duration listened,
    bool validPlay = false,
    bool completed = false,
  }) async {
    if (trackId <= 0) return null;
    return _db
        .into(_db.playHistory)
        .insert(
          PlayHistoryCompanion.insert(
            trackId: trackId,
            playedAt: playedAt.millisecondsSinceEpoch,
            listenedMs: Value(listened.inMilliseconds),
            validPlay: Value(validPlay),
            completed: Value(completed),
          ),
        );
  }

  /// 累加一次播放记录（同一会话的增量时长、有效标记与完成标记）。
  ///
  /// [listened] 是**本次增量**，不是会话总量：`listened_ms` 在原值上累加，
  /// 不新增列。`valid_play` 用累加后的总数判定（≥30 秒，或 ≥曲目时长一半），
  /// 一旦有效就不会被后续片段改回 false；`completed` 同样只置 true。
  Future<void> updatePlay({
    required int id,
    required Duration listened,
    Duration? trackDuration,
    bool completed = false,
  }) async {
    final delta = listened.inMilliseconds;
    final durationMs = trackDuration?.inMilliseconds ?? 0;
    final minValidMs = kValidPlayMinDuration.inMilliseconds;
    await _db.customUpdate(
      'UPDATE play_history SET '
      'listened_ms = listened_ms + ?, '
      'valid_play = MAX(valid_play, CASE '
      '  WHEN listened_ms + ? >= ? THEN 1 '
      '  WHEN ? > 0 AND (listened_ms + ?) * 2 >= ? THEN 1 '
      '  ELSE 0 END), '
      'completed = MAX(completed, ?) '
      'WHERE id = ?',
      variables: [
        Variable.withInt(delta),
        Variable.withInt(delta),
        Variable.withInt(minValidMs),
        Variable.withInt(durationMs),
        Variable.withInt(delta),
        Variable.withInt(durationMs),
        Variable.withInt(completed ? 1 : 0),
        Variable.withInt(id),
      ],
      updates: {_db.playHistory},
    );
  }

  /// 读最近 [days] 天的播放记录（按天升序），供统计聚合。
  Future<List<ListeningDayBucket>> loadListeningStats({
    int days = 7,
    DateTime? today,
  }) async {
    final now = today ?? DateTime.now();
    final cutoff = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(Duration(days: days - 1));
    final rows = await _db
        .customSelect(
          'SELECT played_at, track_id, listened_ms, valid_play FROM play_history '
          'WHERE played_at >= ? ORDER BY played_at ASC',
          variables: [Variable.withInt(cutoff.millisecondsSinceEpoch)],
        )
        .get();
    final merged = <String, ListeningDayBucket>{};
    for (final row in rows) {
      final at = DateTime.fromMillisecondsSinceEpoch(
        row.read<int>('played_at'),
      );
      final day = dayKeyOf(at);
      final trackId = row.read<int>('track_id');
      final playedMs = row.read<int>('listened_ms');
      final valid = row.read<int>('valid_play') != 0 ? 1 : 0;
      final key = '$day|$trackId';
      final prev = merged[key];
      merged[key] = ListeningDayBucket(
        day: day,
        trackId: trackId,
        plays: (prev?.plays ?? 0) + valid,
        playedMs: (prev?.playedMs ?? 0) + playedMs,
        lastPlayedAt: at.millisecondsSinceEpoch,
      );
    }
    final list = merged.values.toList()..sort((a, b) => a.day.compareTo(b.day));
    return list;
  }

  Future<void> clearHistory() async {
    await _db.delete(_db.playHistory).go();
  }

  Future<void> clearListeningStats() async {
    await clearHistory();
  }

  /// 按曲目 id 读若干曲目（Top 曲目展示用）。
  Future<Map<int, Track>> loadTracksByIds(Iterable<int> ids) async {
    final list = ids.where((e) => e > 0).toSet().toList();
    if (list.isEmpty) return const {};
    final out = <int, Track>{};
    for (final id in list) {
      final track = await loadTrack(id);
      if (track != null) out[id] = track;
    }
    return out;
  }

  void _remember(String identity, int trackId) {
    if (identity.isEmpty) return;
    _identityIndex[identity] = trackId;
  }

  // ---- 映射 ----

  Track _toTrack(TrackRow row, List<TrackSource> sources) {
    final artists = jsonDecode(row.artists);
    return Track(
      id: row.id,
      title: row.title,
      artists: artists is List ? artists.map((e) => '$e').toList() : const [],
      album: row.album,
      artwork: row.artwork,
      duration: row.durationMs == null
          ? null
          : Duration(milliseconds: row.durationMs!),
      genre: row.genre,
      releaseDate: row.releaseDate,
      trackSources: sources,
    );
  }

  static String _preferNonEmpty(String existing, String incoming) =>
      existing.trim().isNotEmpty ? existing : incoming;
}
