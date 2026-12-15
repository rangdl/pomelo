import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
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

  /// 临时 id 前缀。未入库的 Track 用它的 identity 生成临时 id，
  /// 入库后由正式 id 替换。
  static const String tmpPrefix = 'tmp:';

  static bool isTemporaryId(String id) => id.startsWith(tmpPrefix);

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
          raw: _decodeRaw(r.raw),
          variants: bySource[r.id] ?? const <TrackVariant>[],
        ),
    ];
  }

  /// 收藏 / 历史列表，按 position 升序。
  Future<List<Track>> loadLibrary(String kind) async {
    final entries =
        await (_db.select(_db.libraryEntries)
              ..where((e) => e.kind.equals(kind))
              ..orderBy([(e) => OrderingTerm.asc(e.position)]))
            .get();
    final out = <Track>[];
    for (final entry in entries) {
      final track = await loadTrack(entry.trackId);
      if (track != null) out.add(track);
    }
    return out;
  }

  /// 内存索引里是否已有该 identity。
  int? lookupIdentity(String identity) => _identityIndex[identity];

  // ---- 入库 ----

  /// 入库一首曲目，返回合并后的实体（本地 id）。
  ///
  /// [kind] 为空表示只入库不加入收藏/历史；非空时同时更新 `library_entries`
  /// （`favorite` 或 `history`）。
  Future<SaveResult> save(Track track, {String? kind}) async {
    return _db.transaction(() async {
      final result = await _saveInTransaction(track);
      if (kind != null) {
        await _upsertLibraryEntry(kind, int.parse(result.track.id));
      }
      return result;
    });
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
      track: created ?? track.copyWith(id: '$id'),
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
            raw: Value(jsonEncode(source.raw)),
            matchKind: Value(kind.name),
            matchScore: Value(score),
            priority: Value(priority),
            createdAt: now,
          ),
        );
    if (source.variants.isNotEmpty) {
      await _db.batch((batch) {
        batch.insertAll(_db.trackVariants, [
          for (final v in source.variants)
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

  /// 收藏 / 历史：position 用「当前最大值 + 1」追加，保证稳定顺序。
  Future<void> _upsertLibraryEntry(String kind, int trackId) async {
    final existing =
        await (_db.select(_db.libraryEntries)
              ..where((e) => e.kind.equals(kind) & e.trackId.equals(trackId)))
            .getSingleOrNull();
    if (existing != null) return;

    final maxPosition = await _db
        .customSelect(
          'SELECT COALESCE(MAX(position), -1) AS m FROM library_entries '
          'WHERE kind = ?',
          variables: [Variable.withString(kind)],
        )
        .map((row) => row.read<int>('m'))
        .getSingle();

    await _db
        .into(_db.libraryEntries)
        .insert(
          LibraryEntriesCompanion.insert(
            kind: kind,
            trackId: trackId,
            position: maxPosition + 1,
            playedAt: Value(DateTime.now().millisecondsSinceEpoch),
          ),
        );

    // 历史有上限，超出后从最旧的一端删。
    if (kind == 'history') {
      await _trim(kind: kind, max: 200);
    }
  }

  Future<void> _trim({required String kind, required int max}) async {
    await _db.customStatement(
      'DELETE FROM library_entries WHERE kind = ? AND position NOT IN ('
      '  SELECT position FROM library_entries WHERE kind = ? '
      '  ORDER BY position DESC LIMIT ?'
      ')',
      [kind, kind, max],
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

  Future<void> clearLibrary(String kind) async {
    await (_db.delete(
      _db.libraryEntries,
    )..where((e) => e.kind.equals(kind))).go();
  }

  /// 移除一条收藏/历史（不影响曲目本身）。
  Future<void> removeLibraryEntry(String kind, int trackId) async {
    await (_db.delete(
      _db.libraryEntries,
    )..where((e) => e.kind.equals(kind) & e.trackId.equals(trackId))).go();
  }

  // ---- 听歌统计 ----

  /// 记录一次播放：按天 + 曲目累加时长，并按阈值累计有效播放次数。
  ///
  /// [trackId] 为本地曲目 id；未知（未入库）传 0，只累计总量。
  /// 写库前由调用方节流（见 `ListeningStatsRecorder`），这里不做去抖。
  Future<void> recordListening({
    required DateTime at,
    required Duration listened,
    required int trackId,
    bool validPlay = false,
  }) async {
    if (listened <= Duration.zero && !validPlay) return;
    final day = dayKeyOf(at);
    final ms = listened.inMilliseconds;
    final existing =
        await (_db.select(_db.listeningStats)
              ..where((t) => t.day.equals(day) & t.trackId.equals(trackId)))
            .getSingleOrNull();
    final nowMs = at.millisecondsSinceEpoch;
    if (existing == null) {
      await _db
          .into(_db.listeningStats)
          .insert(
            ListeningStatsCompanion.insert(
              day: day,
              trackId: Value(trackId),
              plays: Value(validPlay ? 1 : 0),
              playedMs: Value(ms),
              lastPlayedAt: Value(nowMs),
            ),
          );
    } else {
      await (_db.update(
        _db.listeningStats,
      )..where((t) => t.day.equals(day) & t.trackId.equals(trackId))).write(
        ListeningStatsCompanion(
          plays: Value(existing.plays + (validPlay ? 1 : 0)),
          playedMs: Value(existing.playedMs + ms),
          lastPlayedAt: Value(nowMs),
        ),
      );
    }
    await pruneListeningStats(now: at);
  }

  /// 读全部统计桶（按天升序）。
  Future<List<ListeningDayBucket>> loadListeningStats() async {
    final rows = await (_db.select(
      _db.listeningStats,
    )..orderBy([(t) => OrderingTerm.asc(t.day)])).get();
    return [
      for (final r in rows)
        ListeningDayBucket(
          day: r.day,
          trackId: r.trackId,
          plays: r.plays,
          playedMs: r.playedMs,
          lastPlayedAt: r.lastPlayedAt,
        ),
    ];
  }

  /// 只保留最近 35 天。
  Future<void> pruneListeningStats({DateTime? now}) async {
    final cutoff = retentionCutoffDay(now ?? DateTime.now());
    await (_db.delete(
      _db.listeningStats,
    )..where((t) => t.day.isSmallerThanValue(cutoff))).go();
  }

  /// 清空听歌统计。
  Future<void> clearListeningStats() async {
    await _db.delete(_db.listeningStats).go();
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
      trackSources: sources,
    );
  }

  static Map<String, Object?> _decodeRaw(String text) {
    if (text.trim().isEmpty) return const {};
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return {for (final e in decoded.entries) '${e.key}': e.value};
      }
    } catch (_) {
      // raw 是可丢弃缓存：解析失败按空处理，曲目仍可展示。
    }
    return const {};
  }

  static String _preferNonEmpty(String existing, String incoming) =>
      existing.trim().isNotEmpty ? existing : incoming;
}
