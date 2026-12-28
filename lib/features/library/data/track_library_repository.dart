import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../plugins/compat/track_adapter.dart';
import '../../library/domain/matcher.dart';
import '../domain/library_item.dart';
import '../domain/listening_stats.dart';
import '../domain/local_library.dart';
import '../domain/smart_playlist_rule.dart';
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

/// 本地媒体库：曲目入库与查询（schema v7 规范实体模型）。
///
/// 入库流程（见 `docs/local-library-model-refactor.md` §3.2）：
/// 1. 内存索引（本次会话内，转换即合并）；
/// 2. 精确匹配：插件来源按 `(pluginId, sourceKey, externalId)`；
/// 3. 候选裁剪：归一化标题索引，最多 50 条；
/// 4. 逐条判定：版本否决 → 规则合并 → 打分。
///
/// 曲目展示字段落到规范实体（artists / albums / genres / artworks），
/// 来源分两类：插件（`origin_kind='plugin'`）与文件源（`origin_kind='file'`）。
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

  /// 读全部来源（含档位），按 priority 升序、同优先级按写入顺序。
  Future<List<TrackSource>> loadSources(int trackId) async {
    final byTrack = await _loadSourcesBulk([trackId]);
    return byTrack[trackId] ?? const <TrackSource>[];
  }

  /// 批量读多条曲目的来源（一次查 `track_sources` / `track_variants` / `files`）。
  Future<Map<int, List<TrackSource>>> _loadSourcesBulk(
    List<int> trackIds,
  ) async {
    if (trackIds.isEmpty) return const <int, List<TrackSource>>{};
    final rows =
        await (_db.select(_db.trackSources)
              ..where((t) => t.trackId.isIn(trackIds))
              ..orderBy([
                (t) => OrderingTerm.asc(t.priority),
                (t) => OrderingTerm.asc(t.id),
              ]))
            .get();
    if (rows.isEmpty) return const <int, List<TrackSource>>{};
    final variantsBySource = await _loadVariantsBulk(
      rows.map((r) => r.id).toList(),
    );
    // file 来源的文件路径从 files 表读；插件来源从 payload_json 还原 raw。
    final fileIds = rows.map((r) => r.fileId).whereType<int>().toSet().toList();
    final pathById = <int, String>{};
    if (fileIds.isNotEmpty) {
      final files = await (_db.select(
        _db.files,
      )..where((f) => f.id.isIn(fileIds))).get();
      for (final f in files) {
        pathById[f.id] = f.path;
      }
    }
    final out = <int, List<TrackSource>>{};
    for (final r in rows) {
      final source = _sourceFromRow(
        r,
        variants: variantsBySource[r.id] ?? const <TrackVariant>[],
        pathById: pathById,
      );
      if (source == null) continue;
      out.putIfAbsent(r.trackId, () => <TrackSource>[]).add(source);
    }
    return out;
  }

  /// 批量读音质档位（按来源 id 分组）。
  Future<Map<int, List<TrackVariant>>> _loadVariantsBulk(
    List<int> sourceIds,
  ) async {
    if (sourceIds.isEmpty) return const <int, List<TrackVariant>>{};
    final variants = await (_db.select(
      _db.trackVariants,
    )..where((v) => v.sourceId.isIn(sourceIds))).get();
    final out = <int, List<TrackVariant>>{};
    for (final v in variants) {
      out
          .putIfAbsent(v.sourceId, () => <TrackVariant>[])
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
    return out;
  }

  /// 把一条 `track_sources` 行还原成 [TrackSource]。
  ///
  /// 文件来源缺路径（`files` 行缺失或路径为空）时返回 null，与旧实现跳过
  /// 该来源的行为一致。
  static TrackSource? _sourceFromRow(
    TrackSourceRow r, {
    required List<TrackVariant> variants,
    required Map<int, String> pathById,
  }) {
    if (r.originKind == kOriginKindFile) {
      final path = r.fileId == null ? '' : pathById[r.fileId!] ?? '';
      if (path.isEmpty) return null;
      // 文件来源以 `file:<fileSourceId>:<path>` 作为 identity（与写入时一致），
      // 跨文件源的同路径文件互不冲突；旧数据的 `file:<path>` 在此规范化。
      // 本地归档/旧数据在 files.path 里是绝对路径，仍可被代理识别为本地文件。
      final isArchive =
          r.fileSourceId == null ||
          r.originKey.startsWith(kLocalIdentityPrefix);
      // 非归档行：旧格式 `file:<path>` 在此规范化为 `file:<id>:<path>`，
      // 保证 loadSources 输出的 identity 与写入时一致。
      final key = isArchive
          ? '$kLocalIdentityPrefix$path'
          : _fileOriginKey(path, fileSourceId: r.fileSourceId);
      return TrackSource(
        id: path,
        pluginId: isArchive ? kLocalPluginId : null,
        variants: variants,
        originKind: kOriginKindFile,
        fileSourceId: r.fileSourceId,
        fileId: r.fileId,
        filePath: path,
        originKey: key,
        startMs: r.startMs,
        endMs: r.endMs,
        cuePath: r.cuePath,
        qualityScore: r.qualityScore,
        priority: r.priority,
      );
    }
    final payload = r.payloadJson;
    return TrackSource(
      id: r.externalId ?? '',
      pluginId: r.pluginId,
      sourceKey: r.sourceKey,
      raw: payload.isEmpty || payload == '{}'
          ? const <String, Object?>{}
          : rawFromStorage(payload),
      variants: variants,
      originKind: kOriginKindPlugin,
      originKey: r.originKey,
      startMs: r.startMs,
      endMs: r.endMs,
      cuePath: r.cuePath,
      qualityScore: r.qualityScore,
      priority: r.priority,
    );
  }

  /// 收藏列表，按 position 升序。
  Future<List<Track>> loadFavorites() async {
    final rows =
        await (_db.select(_db.trackUserState)
              ..where((s) => s.loved.equals(true))
              ..orderBy([
                (s) => OrderingTerm.asc(s.favoritePosition),
                (s) => OrderingTerm.asc(s.trackId),
              ]))
            .get();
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

  // ---- 本地音乐库浏览 ----

  /// 本地音乐库曲目：只含带本地来源（`origin_kind='file'`）的已入库曲目，
  /// 不混插件在线内容。
  ///
  /// - [query] 非空时按标题 / 歌手 / 专辑模糊过滤（英文不区分大小写，
  ///   用户输入的 `%` `_` `\` 按字面匹配）；
  /// - [sort] 排序方式，标题走 `tracks.title_sort_key`；
  /// - [albumId] / [artistId] / [genreId] 用于专辑 / 歌手 / 流派详情页过滤；
  /// - [limit] 为 null 时返回全部匹配曲目（「播放全部」用），否则按
  ///   [offset] 分页。
  Future<List<Track>> loadLocalTracks({
    String query = '',
    LocalTrackSort sort = LocalTrackSort.title,
    int? albumId,
    int? artistId,
    int? genreId,
    int? limit,
    int offset = 0,
  }) async {
    final where = <String>[_localTrackExists('t')];
    final vars = <Variable<Object>>[];
    final pattern = _likePattern(query);
    if (pattern != null) {
      where.add(
        '(t.title LIKE ?$_likeEscape'
        ' OR EXISTS (SELECT 1 FROM track_artists ta'
        ' JOIN artists a ON a.id = ta.artist_id'
        ' WHERE ta.track_id = t.id AND a.name LIKE ?$_likeEscape)'
        ' OR EXISTS (SELECT 1 FROM albums al'
        ' WHERE al.id = t.album_id AND al.title LIKE ?$_likeEscape))',
      );
      vars
        ..add(Variable.withString(pattern))
        ..add(Variable.withString(pattern))
        ..add(Variable.withString(pattern));
    }
    if (albumId != null) {
      where.add('t.album_id = ?');
      vars.add(Variable.withInt(albumId));
    }
    if (artistId != null) {
      where.add(
        "EXISTS (SELECT 1 FROM track_artists ta WHERE ta.track_id = t.id"
        " AND ta.artist_id = ? AND ta.role = 'main')",
      );
      vars.add(Variable.withInt(artistId));
    }
    if (genreId != null) {
      where.add(
        'EXISTS (SELECT 1 FROM track_genres tg WHERE tg.track_id = t.id'
        ' AND tg.genre_id = ?)',
      );
      vars.add(Variable.withInt(genreId));
    }
    final orderBy = switch (sort) {
      LocalTrackSort.title =>
        't.title_sort_key ASC, t.title COLLATE NOCASE ASC, t.id ASC',
      LocalTrackSort.artist =>
        'artist_name COLLATE NOCASE ASC, t.title_sort_key ASC, t.id ASC',
      LocalTrackSort.album =>
        'album_title COLLATE NOCASE ASC, t.disc_no ASC, t.track_no ASC,'
            ' t.title_sort_key ASC, t.id ASC',
      LocalTrackSort.addedAt => 'added_at DESC, t.id DESC',
      LocalTrackSort.rating =>
        'CASE WHEN s.rating IS NULL THEN 1 ELSE 0 END, s.rating DESC,'
            ' t.title_sort_key ASC, t.id ASC',
    };
    final rows = await _db
        .customSelect(
          'SELECT t.id AS id,'
          ' $_mainArtistSql AS artist_name,'
          ' $_albumTitleSql AS album_title,'
          ' $_localAddedAtSql AS added_at'
          ' FROM tracks t'
          ' LEFT JOIN track_user_state s ON s.track_id = t.id'
          ' WHERE ${where.join(' AND ')}'
          ' ORDER BY $orderBy'
          ' LIMIT ? OFFSET ?',
          variables: [
            ...vars,
            Variable.withInt(limit ?? -1),
            Variable.withInt(offset),
          ],
        )
        .get();
    return _hydrateTracks([for (final r in rows) r.read<int>('id')]);
  }

  /// 智能歌单动态求值：按 [SmartPlaylistRule] 中的全部条件 AND 组合，
  /// 查询本地媒体库中已入库的曲目（不限来源类型）。
  ///
  /// - 流派 / 歌手按名称匹配（忽略大小写，歌手只认主歌手）；
  /// - 收藏 / 播放次数 / 最近播放读 `track_user_state`；
  /// - 时长（毫秒）读 `tracks.duration_ms`，未知时长（0）不满足范围条件；
  /// - [now] 可注入，便于测试「最近 N 天播放过」的边界；
  /// - 返回顺序与本地库默认一致（标题排序）。
  Future<List<Track>> loadSmartPlaylistTracks(
    SmartPlaylistRule rule, {
    DateTime? now,
    int? limit,
    int offset = 0,
  }) async {
    if (rule.isEmpty) return const <Track>[];
    final where = <String>[];
    final vars = <Variable<Object>>[];

    final genre = rule.genre.trim();
    if (genre.isNotEmpty) {
      where.add(
        'EXISTS (SELECT 1 FROM track_genres tg'
        ' JOIN genres g ON g.id = tg.genre_id'
        ' WHERE tg.track_id = t.id AND g.name = ? COLLATE NOCASE)',
      );
      vars.add(Variable.withString(genre));
    }
    final artist = rule.artist.trim();
    if (artist.isNotEmpty) {
      where.add(
        'EXISTS (SELECT 1 FROM track_artists ta'
        ' JOIN artists a ON a.id = ta.artist_id'
        " WHERE ta.track_id = t.id AND ta.role = 'main'"
        ' AND a.name = ? COLLATE NOCASE)',
      );
      vars.add(Variable.withString(artist));
    }
    if (rule.loved == true) {
      where.add('COALESCE(s.loved, 0) = 1');
    } else if (rule.loved == false) {
      where.add('COALESCE(s.loved, 0) = 0');
    }
    final minPlayCount = rule.minPlayCount;
    if (minPlayCount != null && minPlayCount > 0) {
      where.add('COALESCE(s.play_count, 0) >= ?');
      vars.add(Variable.withInt(minPlayCount));
    }
    final playedWithinDays = rule.playedWithinDays;
    if (playedWithinDays != null && playedWithinDays > 0) {
      final since =
          (now ?? DateTime.now()).millisecondsSinceEpoch -
          playedWithinDays * Duration.millisecondsPerDay;
      where.add('s.last_played_at IS NOT NULL AND s.last_played_at >= ?');
      vars.add(Variable.withInt(since));
    }
    final minDurationMs = rule.minDurationMs;
    if (minDurationMs != null && minDurationMs > 0) {
      where.add('t.duration_ms > 0 AND t.duration_ms >= ?');
      vars.add(Variable.withInt(minDurationMs));
    }
    final maxDurationMs = rule.maxDurationMs;
    if (maxDurationMs != null && maxDurationMs > 0) {
      where.add('t.duration_ms > 0 AND t.duration_ms <= ?');
      vars.add(Variable.withInt(maxDurationMs));
    }

    final rows = await _db
        .customSelect(
          'SELECT t.id AS id FROM tracks t'
          ' LEFT JOIN track_user_state s ON s.track_id = t.id'
          ' WHERE ${where.isEmpty ? '1 = 1' : where.join(' AND ')}'
          ' ORDER BY t.title_sort_key ASC, t.title COLLATE NOCASE ASC,'
          ' t.id ASC'
          ' LIMIT ? OFFSET ?',
          variables: [
            ...vars,
            Variable.withInt(limit ?? -1),
            Variable.withInt(offset),
          ],
        )
        .get();
    return _hydrateTracks([for (final r in rows) r.read<int>('id')]);
  }

  /// 本地音乐库专辑：只统计带本地来源的曲目，按专辑标题排序。
  ///
  /// [query] 非空时匹配专辑标题或专辑内任一首本地曲目的主歌手。
  Future<List<LocalAlbum>> loadLocalAlbums({String query = ''}) async {
    final where = <String>[
      'EXISTS (SELECT 1 FROM tracks t WHERE t.album_id = al.id'
          ' AND ${_localTrackExists('t')})',
    ];
    final vars = <Variable<Object>>[];
    final pattern = _likePattern(query);
    if (pattern != null) {
      where.add(
        '(al.title LIKE ?$_likeEscape'
        ' OR EXISTS (SELECT 1 FROM tracks t'
        ' JOIN track_artists ta ON ta.track_id = t.id AND ta.role = \'main\''
        ' JOIN artists a ON a.id = ta.artist_id'
        ' WHERE t.album_id = al.id AND a.name LIKE ?$_likeEscape))',
      );
      vars
        ..add(Variable.withString(pattern))
        ..add(Variable.withString(pattern));
    }
    final rows = await _db
        .customSelect(
          'SELECT al.id AS id, al.title AS title, al.year AS year,'
          ' (SELECT ar.url FROM artworks ar WHERE ar.id = $_albumCoverIdSql)'
          ' AS artwork_url,'
          ' $_albumArtistSql AS artist_name,'
          ' (SELECT COUNT(*) FROM tracks t WHERE t.album_id = al.id'
          ' AND ${_localTrackExists('t')}) AS track_count'
          ' FROM albums al'
          ' WHERE ${where.join(' AND ')}'
          ' ORDER BY al.title COLLATE NOCASE ASC, al.id ASC',
          variables: vars,
        )
        .get();
    return [
      for (final r in rows)
        LocalAlbum(
          id: r.read<int>('id'),
          title: r.read<String>('title'),
          artist: r.readNullable<String>('artist_name') ?? '',
          artwork: r.readNullable<String>('artwork_url') ?? '',
          trackCount: r.read<int>('track_count'),
          year: r.readNullable<int>('year'),
        ),
    ];
  }

  /// 本地音乐库歌手：只统计以该歌手为主歌手的本地曲目，按名字排序。
  Future<List<LocalArtist>> loadLocalArtists({String query = ''}) async {
    final where = <String>[
      'EXISTS (SELECT 1 FROM track_artists ta'
          ' JOIN tracks t ON t.id = ta.track_id'
          " WHERE ta.artist_id = a.id AND ta.role = 'main'"
          ' AND ${_localTrackExists('t')})',
    ];
    final vars = <Variable<Object>>[];
    final pattern = _likePattern(query);
    if (pattern != null) {
      where.add('a.name LIKE ?$_likeEscape');
      vars.add(Variable.withString(pattern));
    }
    final rows = await _db
        .customSelect(
          'SELECT a.id AS id, a.name AS name,'
          ' (SELECT COUNT(DISTINCT t.id) FROM track_artists ta'
          ' JOIN tracks t ON t.id = ta.track_id'
          " WHERE ta.artist_id = a.id AND ta.role = 'main'"
          ' AND ${_localTrackExists('t')}) AS track_count,'
          ' (SELECT ar.url FROM artworks ar WHERE ar.id = $_artistCoverIdSql)'
          ' AS artwork_url'
          ' FROM artists a'
          ' WHERE ${where.join(' AND ')}'
          ' ORDER BY a.name COLLATE NOCASE ASC, a.id ASC',
          variables: vars,
        )
        .get();
    return [
      for (final r in rows)
        LocalArtist(
          id: r.read<int>('id'),
          name: r.read<String>('name'),
          artwork: r.readNullable<String>('artwork_url') ?? '',
          trackCount: r.read<int>('track_count'),
        ),
    ];
  }

  /// 本地音乐库流派：只统计带本地来源的曲目，按名字排序。
  Future<List<LocalGenre>> loadLocalGenres({String query = ''}) async {
    final where = <String>[
      'EXISTS (SELECT 1 FROM track_genres tg'
          ' JOIN tracks t ON t.id = tg.track_id'
          ' WHERE tg.genre_id = g.id AND ${_localTrackExists('t')})',
    ];
    final vars = <Variable<Object>>[];
    final pattern = _likePattern(query);
    if (pattern != null) {
      where.add('g.name LIKE ?$_likeEscape');
      vars.add(Variable.withString(pattern));
    }
    final rows = await _db
        .customSelect(
          'SELECT g.id AS id, g.name AS name,'
          ' (SELECT COUNT(*) FROM track_genres tg'
          ' JOIN tracks t ON t.id = tg.track_id'
          ' WHERE tg.genre_id = g.id AND ${_localTrackExists('t')})'
          ' AS track_count'
          ' FROM genres g'
          ' WHERE ${where.join(' AND ')}'
          ' ORDER BY g.name COLLATE NOCASE ASC, g.id ASC',
          variables: vars,
        )
        .get();
    return [
      for (final r in rows)
        LocalGenre(
          id: r.read<int>('id'),
          name: r.read<String>('name'),
          trackCount: r.read<int>('track_count'),
        ),
    ];
  }

  /// 全部流派名称（规则编辑器选项）；[localOnly] 为 true 时只统计带本地来源的曲目。
  Future<List<String>> loadGenreNames({bool localOnly = false}) async {
    final localFilter = localOnly ? ' AND ${_localTrackExists('t')}' : '';
    final rows = await _db
        .customSelect(
          'SELECT g.name AS name FROM genres g'
          ' WHERE EXISTS (SELECT 1 FROM track_genres tg'
          ' JOIN tracks t ON t.id = tg.track_id'
          ' WHERE tg.genre_id = g.id$localFilter)'
          ' ORDER BY g.name COLLATE NOCASE ASC, g.id ASC',
        )
        .get();
    return [for (final r in rows) r.read<String>('name')];
  }

  /// 全部主歌手名称（规则编辑器选项）；[localOnly] 为 true 时只统计本地来源曲目。
  Future<List<String>> loadArtistNames({bool localOnly = false}) async {
    final localFilter = localOnly ? ' AND ${_localTrackExists('t')}' : '';
    final rows = await _db
        .customSelect(
          'SELECT a.name AS name FROM artists a'
          ' WHERE EXISTS (SELECT 1 FROM track_artists ta'
          ' JOIN tracks t ON t.id = ta.track_id'
          " WHERE ta.artist_id = a.id AND ta.role = 'main'$localFilter)"
          ' ORDER BY a.name COLLATE NOCASE ASC, a.id ASC',
        )
        .get();
    return [for (final r in rows) r.read<String>('name')];
  }

  /// 「曲目带本地来源」的 SQL 条件（文件源扫描 + 边听边存归档）。
  static String _localTrackExists(String alias) =>
      'EXISTS (SELECT 1 FROM track_sources ts WHERE ts.track_id = $alias.id'
      " AND ts.origin_kind = 'file')";

  /// SQL `LIKE` 的转义子句：用 `\` 作转义符，关键词里的通配符按字面匹配。
  static const String _likeEscape = r" ESCAPE '\'";

  /// 曲目首歌手名（按 position 顺序的第一位主歌手）。
  static const String _mainArtistSql =
      "COALESCE((SELECT a.name FROM track_artists ta"
      ' JOIN artists a ON a.id = ta.artist_id'
      " WHERE ta.track_id = t.id AND ta.role = 'main'"
      " ORDER BY ta.position ASC, a.id ASC LIMIT 1), '')";

  /// 曲目所属专辑标题。
  static const String _albumTitleSql =
      "COALESCE((SELECT al.title FROM albums al WHERE al.id = t.album_id), '')";

  /// 曲目加入本地库的时间：本地来源里最早的一条 `added_at`。
  static const String _localAddedAtSql =
      'COALESCE((SELECT MIN(ts.added_at) FROM track_sources ts'
      " WHERE ts.track_id = t.id AND ts.origin_kind = 'file'), t.created_at)";

  /// 专辑封面：专辑自身封面优先，没有时回落到专辑内第一首本地曲目的封面。
  static const String _albumCoverIdSql =
      'COALESCE(al.artwork_id, (SELECT t2.artwork_id FROM tracks t2'
      ' WHERE t2.album_id = al.id AND t2.artwork_id IS NOT NULL'
      " AND EXISTS (SELECT 1 FROM track_sources ts WHERE ts.track_id = t2.id"
      " AND ts.origin_kind = 'file')"
      ' ORDER BY t2.disc_no ASC, t2.track_no ASC, t2.id ASC LIMIT 1))';

  /// 专辑展示艺人：专辑内第一首本地曲目的主歌手。
  static const String _albumArtistSql =
      '(SELECT a.name FROM tracks t2'
      ' JOIN track_artists ta ON ta.track_id = t2.id AND ta.role = \'main\''
      ' JOIN artists a ON a.id = ta.artist_id'
      ' WHERE t2.album_id = al.id'
      " AND EXISTS (SELECT 1 FROM track_sources ts WHERE ts.track_id = t2.id"
      " AND ts.origin_kind = 'file')"
      ' ORDER BY t2.disc_no ASC, t2.track_no ASC, ta.position ASC, a.id ASC'
      ' LIMIT 1)';

  /// 歌手封面：歌手自身头像优先，没有时回落到其第一首本地曲目的封面。
  static const String _artistCoverIdSql =
      'COALESCE(a.artwork_id, (SELECT t2.artwork_id FROM track_artists ta2'
      ' JOIN tracks t2 ON t2.id = ta2.track_id'
      ' WHERE ta2.artist_id = a.id AND ta2.role = \'main\''
      ' AND t2.artwork_id IS NOT NULL'
      " AND EXISTS (SELECT 1 FROM track_sources ts WHERE ts.track_id = t2.id"
      " AND ts.origin_kind = 'file')"
      ' ORDER BY t2.id ASC LIMIT 1))';

  /// 构造 SQL `LIKE` 的模糊匹配串；关键词为空时返回 null（不过滤）。
  static String? _likePattern(String query) {
    final text = query.trim();
    if (text.isEmpty) return null;
    final escaped = text
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
    return '%$escaped%';
  }

  /// 批量还原曲目（来源 / 歌手 / 专辑 / 流派 / 封面各查一次），按 [ids] 顺序返回。
  ///
  /// 列表页一次加载上百首，逐条 [loadTrack] 会把查询放大成 N 倍。
  Future<List<Track>> _hydrateTracks(List<int> ids) async {
    if (ids.isEmpty) return const <Track>[];
    final rows = await (_db.select(
      _db.tracks,
    )..where((t) => t.id.isIn(ids))).get();
    if (rows.isEmpty) return const <Track>[];
    final rowById = {for (final r in rows) r.id: r};
    final trackIds = rowById.keys.toList();
    final sources = await _loadSourcesBulk(trackIds);
    final artists = await _loadMainArtistsBulk(trackIds);
    final genres = await _loadFirstGenresBulk(trackIds);

    final albumTitles = <int, String>{};
    final albumIds = rows.map((r) => r.albumId).whereType<int>().toSet();
    if (albumIds.isNotEmpty) {
      final albumRows = await (_db.select(
        _db.albums,
      )..where((a) => a.id.isIn(albumIds))).get();
      for (final a in albumRows) {
        albumTitles[a.id] = a.title;
      }
    }
    final artworkUrls = <int, String>{};
    final artworkIds = rows.map((r) => r.artworkId).whereType<int>().toSet();
    if (artworkIds.isNotEmpty) {
      final artworkRows = await (_db.select(
        _db.artworks,
      )..where((a) => a.id.isIn(artworkIds))).get();
      for (final a in artworkRows) {
        artworkUrls[a.id] = a.url;
      }
    }
    final out = <Track>[];
    for (final id in ids) {
      final row = rowById[id];
      if (row == null) continue;
      out.add(
        _trackFrom(
          row,
          sources: sources[id] ?? const <TrackSource>[],
          artists: artists[id] ?? const <String>[],
          album: row.albumId == null ? '' : albumTitles[row.albumId!] ?? '',
          genre: genres[id] ?? '',
          artwork: row.artworkId == null
              ? ''
              : artworkUrls[row.artworkId!] ?? '',
        ),
      );
    }
    return out;
  }

  /// 批量读主歌手名（按 position 顺序）。
  Future<Map<int, List<String>>> _loadMainArtistsBulk(
    List<int> trackIds,
  ) async {
    if (trackIds.isEmpty) return const <int, List<String>>{};
    final placeholders = List.filled(trackIds.length, '?').join(', ');
    final rows = await _db
        .customSelect(
          'SELECT ta.track_id AS track_id, a.name AS name FROM track_artists ta'
          ' JOIN artists a ON a.id = ta.artist_id'
          " WHERE ta.role = 'main' AND ta.track_id IN ($placeholders)"
          ' ORDER BY ta.track_id ASC, ta.position ASC, a.id ASC',
          variables: [for (final id in trackIds) Variable.withInt(id)],
        )
        .get();
    final out = <int, List<String>>{};
    for (final r in rows) {
      out
          .putIfAbsent(r.read<int>('track_id'), () => <String>[])
          .add(r.read<String>('name'));
    }
    return out;
  }

  /// 批量读每首曲目的第一个流派（按流派 id 升序，与 [loadTrack] 一致）。
  Future<Map<int, String>> _loadFirstGenresBulk(List<int> trackIds) async {
    if (trackIds.isEmpty) return const <int, String>{};
    final placeholders = List.filled(trackIds.length, '?').join(', ');
    final rows = await _db
        .customSelect(
          'SELECT tg.track_id AS track_id, g.name AS name FROM track_genres tg'
          ' JOIN genres g ON g.id = tg.genre_id'
          ' WHERE tg.track_id IN ($placeholders)'
          ' ORDER BY tg.track_id ASC, g.id ASC',
          variables: [for (final id in trackIds) Variable.withInt(id)],
        )
        .get();
    final out = <int, String>{};
    for (final r in rows) {
      out.putIfAbsent(r.read<int>('track_id'), () => r.read<String>('name'));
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
              (s) =>
                  s.trackId.equals(trackId) &
                  s.originKind.equals(kOriginKindPlugin) &
                  s.pluginId.equals(pluginId),
            ))
            .get();
    if (existing.isNotEmpty) return;
    // 优先级要排在该曲目全部来源之后，不能只数同插件行数。
    final maxPriority = await _maxSourcePriority(trackId);
    await _insertPluginSource(
      trackId,
      TrackSource(id: sourceId, pluginId: pluginId, sourceKey: sourceKey),
      maxPriority + 1,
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
                (s) =>
                    s.trackId.equals(trackId) &
                    s.originKind.equals(kOriginKindFile),
              )
              ..orderBy([
                (s) => OrderingTerm.asc(s.priority),
                (s) => OrderingTerm.asc(s.id),
              ]))
            .get();
    if (rows.isNotEmpty) {
      // 已有本地来源：只更新归档路径（文件行与 origin_key），保留原优先级。
      final fileSourceId =
          rows.first.fileSourceId ??
          await _ensureDefaultFileSource(DateTime.now().millisecondsSinceEpoch);
      final fileId = await _upsertFile(
        fileSourceId,
        sourceId,
        DateTime.now().millisecondsSinceEpoch,
      );
      await (_db.update(
        _db.trackSources,
      )..where((s) => s.id.equals(rows.first.id))).write(
        TrackSourcesCompanion(
          fileSourceId: Value(fileSourceId),
          fileId: Value(fileId),
          originKey: Value('$kLocalIdentityPrefix$sourceId'),
        ),
      );
      return true;
    }
    final maxPriority = await _maxSourcePriority(trackId);
    await _insertFileSource(
      trackId,
      TrackSource(
        id: sourceId,
        pluginId: pluginId,
        originKind: kOriginKindFile,
        originKey: '$kLocalIdentityPrefix$sourceId',
        priority: maxPriority + 1,
      ),
      maxPriority + 1,
    );
    return true;
  }

  /// 删除曲目的本地来源（「已下载」删除用），返回是否删掉了整条曲目。
  ///
  /// - 只删 `origin_kind = 'file'` 的来源行；[path] 非空时只删对应路径的来源；
  /// - 曲目没有任何剩余来源时整条删除，避免留下无法播放的幽灵曲目；
  /// - 仍被其它来源引用的文件行保留，孤立的文件行一并清理。
  Future<bool> removeLocalSources(int trackId, {String? path}) async {
    if (trackId <= 0) return false;
    final rows =
        await (_db.select(_db.trackSources)..where(
              (s) =>
                  s.trackId.equals(trackId) &
                  s.originKind.equals(kOriginKindFile),
            ))
            .get();
    if (rows.isEmpty) return false;

    final fileIds = rows.map((r) => r.fileId).whereType<int>().toSet();
    final pathById = <int, String>{};
    if (fileIds.isNotEmpty) {
      final files = await (_db.select(
        _db.files,
      )..where((f) => f.id.isIn(fileIds.toList()))).get();
      for (final f in files) {
        pathById[f.id] = f.path;
      }
    }

    final trimmed = path?.trim() ?? '';
    final targets = <TrackSourceRow>[];
    for (final r in rows) {
      if (trimmed.isEmpty) {
        targets.add(r);
        continue;
      }
      final filePath = r.fileId == null ? null : pathById[r.fileId!];
      if (filePath == trimmed ||
          r.originKey == '$kLocalIdentityPrefix$trimmed') {
        targets.add(r);
      }
    }
    if (targets.isEmpty) return false;

    final touchedFileIds = <int>{};
    for (final r in targets) {
      await (_db.delete(
        _db.trackSources,
      )..where((s) => s.id.equals(r.id))).go();
      if (r.fileId != null) touchedFileIds.add(r.fileId!);
    }

    for (final fileId in touchedFileIds) {
      final refs = await (_db.select(
        _db.trackSources,
      )..where((s) => s.fileId.equals(fileId))).get();
      if (refs.isEmpty) {
        await (_db.delete(_db.files)..where((f) => f.id.equals(fileId))).go();
      }
    }

    final remaining = await (_db.select(
      _db.trackSources,
    )..where((s) => s.trackId.equals(trackId))).get();
    if (remaining.isEmpty) {
      await (_db.delete(_db.tracks)..where((t) => t.id.equals(trackId))).go();
      return true;
    }
    return false;
  }

  /// 按来源 identity 查本地曲目 id（与入库精确匹配同规则）。
  Future<int?> findTrackIdBySource(TrackSource source) async {
    if (source.id.isEmpty) return null;
    final pluginId = source.pluginId ?? '';
    if (pluginId.isEmpty || pluginId == kLocalPluginId) return null;
    final key = source.sourceKey;
    final query = _db.select(_db.trackSources);
    if (key != null && key.isNotEmpty) {
      query.where(
        (t) =>
            t.originKind.equals(kOriginKindPlugin) &
            t.sourceKey.equals(key) &
            t.externalId.equals(source.id),
      );
    } else {
      query.where(
        (t) =>
            t.originKind.equals(kOriginKindPlugin) &
            t.pluginId.equals(pluginId) &
            t.externalId.equals(source.id),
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

  /// 统一入库管线：来源适配层产出的 [LibraryItem] 走这里落库。
  ///
  /// 与 [save] 共用同一套匹配 / 合并 / 实体解析；差别是额外写入插件与
  /// 文件源共有的扩展字段（流派、专辑艺人、作曲作词、音频属性、CUE 区间、
  /// 封面哈希等）。重复入库幂等：同 identity 的来源只更新来源行，不重复插入。
  Future<SaveResult> saveItem(LibraryItem item) async {
    final track = item.toTrack();
    return _db.transaction(() async {
      final result = await _saveInTransaction(track);
      final trackId = result.track.id;
      if (trackId == null) return result;
      await _applyItemExtras(trackId, item);
      final refreshed = await loadTrack(trackId);
      return SaveResult(
        track: refreshed ?? result.track,
        kind: result.kind,
        score: result.score,
        created: result.created,
      );
    });
  }

  /// 把 [LibraryItem] 中超出 [Track] 的扩展字段写入规范实体。
  Future<void> _applyItemExtras(int trackId, LibraryItem item) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final row = await (_db.select(
      _db.tracks,
    )..where((t) => t.id.equals(trackId))).getSingleOrNull();
    if (row == null) return;

    // 曲目展示字段：只补空，不覆盖已有值。
    final albumArtist = _nonEmpty(item.albumArtist);
    final composer = _nonEmpty(item.composer);
    final lyricist = _nonEmpty(item.lyricist);
    await (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
      TracksCompanion(
        trackNo: Value(row.trackNo ?? item.trackNo),
        discNo: Value(row.discNo ?? item.discNo),
        year: Value(row.year ?? item.year),
        composer: Value(_nonEmpty(row.composer) ?? composer),
        lyricist: Value(_nonEmpty(row.lyricist) ?? lyricist),
        updatedAt: Value(now),
      ),
    );

    // 多角色艺人：main 已由 _syncTrackArtists 维护，这里补 album_artist /
    // composer / lyricist（存在时）。
    if (albumArtist != null) {
      await _syncArtistRole(trackId, 'album_artist', [albumArtist]);
    }
    if (composer != null) {
      await _syncArtistRole(trackId, 'composer', [composer]);
    }
    if (lyricist != null) {
      await _syncArtistRole(trackId, 'lyricist', [lyricist]);
    }

    // 多流派：至少包含第一个流派，全部保留。
    final genres = [
      for (final g in item.genres)
        if (g.trim().isNotEmpty) g.trim(),
    ];
    if (genres.isEmpty && _nonEmpty(row.title) != null) {
      // Track.genre 已由 save 写入，这里不再重复。
    } else if (genres.isNotEmpty) {
      await _syncTrackGenres(trackId, genres);
    }

    // 封面：优先使用内容哈希；否则按 URL 派生占位。
    if (item.artworkHash != null && item.artworkHash!.trim().isNotEmpty) {
      final artworkId = await _resolveArtworkByHash(
        hash: item.artworkHash!.trim(),
        url: item.artworkUrl ?? '',
        source: item.isFileSource ? 'embedded' : 'remote',
        now: now,
      );
      await (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion(artworkId: Value(artworkId)),
      );
    }

    // 音频属性：写 files.audio_json（文件来源已有 fileId 时）。
    final audio = item.audio;
    if (audio != null && item.fileId != null) {
      await (_db.update(_db.files)..where((f) => f.id.equals(item.fileId!)))
          .write(FilesCompanion(audioJson: Value(jsonEncode(audio.toJson()))));
    }

    // 内嵌歌词：写入 lyrics（is_active=true）。
    final lyric = item.embeddedLyric;
    if (lyric != null && lyric.trim().isNotEmpty) {
      final content = lyric.trim();
      final hash = sha256.convert(utf8.encode(content)).toString();
      await _db.customStatement(
        'INSERT OR IGNORE INTO lyrics(track_id, format, content, content_hash, '
        "source, offset_ms, confidence, is_active, created_at) "
        "VALUES (?, 'lrc', ?, ?, ?, 0, 1.0, 1, ?)",
        [trackId, content, hash, item.isFileSource ? 'embedded' : 'file', now],
      );
    }
  }

  Future<void> _syncArtistRole(
    int trackId,
    String role,
    List<String> names,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await (_db.delete(
      _db.trackArtists,
    )..where((a) => a.trackId.equals(trackId) & a.role.equals(role))).go();
    final seen = <int>{};
    var position = 0;
    for (final raw in names) {
      final name = raw.trim();
      if (name.isEmpty) continue;
      final artistId = await _resolveArtist(name, now);
      if (!seen.add(artistId)) continue;
      await _db.customStatement(
        'INSERT OR IGNORE INTO track_artists(track_id, artist_id, role, '
        'position) VALUES (?, ?, ?, ?)',
        [trackId, artistId, role, position++],
      );
    }
  }

  Future<void> _syncTrackGenres(int trackId, List<String> names) async {
    await (_db.delete(
      _db.trackGenres,
    )..where((g) => g.trackId.equals(trackId))).go();
    final seen = <int>{};
    for (final name in names) {
      final genreId = await _resolveGenre(name);
      if (!seen.add(genreId)) continue;
      await _db.customStatement(
        'INSERT OR IGNORE INTO track_genres(track_id, genre_id) VALUES (?, ?)',
        [trackId, genreId],
      );
    }
  }

  Future<int> _resolveArtworkByHash({
    required String hash,
    required String url,
    required String source,
    required int now,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT id FROM artworks WHERE hash = ? LIMIT 1',
          variables: [Variable.withString(hash)],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      'INSERT INTO artworks(hash, source, url, width, height, palette, '
      'cache_path, created_at) VALUES (?, ?, ?, NULL, NULL, NULL, ?, ?)',
      [hash, source, url, '', now],
    );
    return _lastInsertId();
  }

  static String? _nonEmpty(String? value) {
    final text = (value ?? '').trim();
    return text.isEmpty ? null : text;
  }

  Future<SaveResult> _saveInTransaction(Track track) async {
    final source = track.primarySource;
    if (source == null) {
      // 没有来源信息：只能按 identity 退化处理，不入库来源。
      throw ArgumentError('曲目没有播放来源，无法入库：${track.title}');
    }
    // 聚合搜索合并出的曲目会挂着多条来源：任一来源命中已有曲目都要并进去，
    // 否则另一条来源会被当成新曲目重复入库（或撞来源唯一索引）。
    final sources = track.trackSources.isEmpty
        ? <TrackSource>[source]
        : track.trackSources;

    // ① 内存索引
    for (final candidate in sources) {
      final candidateIdentity = _sourceIdentity(candidate);
      final cachedId = _identityIndex[candidateIdentity];
      if (cachedId == null) continue;
      final existing = await loadTrack(cachedId);
      if (existing != null) {
        // 命中内存索引也要**落库**，不能只返回合并结果：
        // 这次带来的新来源（另一插件的同曲）与补全的展示字段（封面、
        // 时长等）如果只存在于返回值里，UI 看着是对的，重启就没了。
        // 直接复用 _mergeInto，与「精确查库」路径保持同一套写入语义。
        final merged = await _mergeInto(cachedId, track, MatchKind.exact, 1.0);
        _rememberSources(track, cachedId);
        return SaveResult(track: merged, kind: MatchKind.exact, score: 1.0);
      }
      _identityIndex.remove(candidateIdentity);
    }

    // ② 精确查库
    for (final candidate in sources) {
      final exact = await _findBySource(candidate);
      if (exact == null) continue;
      final merged = await _mergeInto(exact, track, MatchKind.exact, 1.0);
      _rememberSources(track, exact);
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
      _rememberSources(track, bestTrackId);
      return SaveResult(
        track: merged,
        kind: bestResult.kind,
        score: bestResult.score,
      );
    }

    // ⑤ 新建
    final id = await _insertTrack(track);
    _rememberSources(track, id);
    final created = await loadTrack(id);
    return SaveResult(
      track: created ?? track.copyWith(id: id),
      kind: MatchKind.created,
      score: 0,
      created: true,
    );
  }

  Future<int?> _findBySource(TrackSource source) async {
    final pluginId = source.pluginId ?? '';
    if (source.originKind == kOriginKindFile) {
      final path = source.filePath ?? source.id;
      if (path.isEmpty) return null;
      final archiveKey = '$kLocalIdentityPrefix$path';
      final legacyFileKey = _fileOriginKey(path);
      final isArchive =
          pluginId == kLocalPluginId ||
          source.originKey.startsWith(kLocalIdentityPrefix);
      // 本地归档：identity 保持 `local:<绝对路径>`，按 local: 前缀匹配，
      // 同时兼容旧数据里可能出现的 `file:<path>` 行。
      if (isArchive) {
        final rows =
            await (_db.select(_db.trackSources)
                  ..where(
                    (t) =>
                        t.originKind.equals(kOriginKindFile) &
                        (t.originKey.equals(archiveKey) |
                            t.originKey.equals(legacyFileKey)) &
                        t.startMs.equals(source.startMs),
                  )
                  ..orderBy([(t) => OrderingTerm.asc(t.id)])
                  ..limit(1))
                .get();
        return rows.isEmpty ? null : rows.first.trackId;
      }
      final fileSourceId = source.fileSourceId;
      if (fileSourceId != null) {
        // 新格式：按 fileSourceId + startMs 查找；兼容旧数据的
        // `file:<path>` 与 `local:<path>` 两种键（旧行同属该文件源）。
        final canonicalKey = _fileOriginKey(path, fileSourceId: fileSourceId);
        final rows =
            await (_db.select(_db.trackSources)
                  ..where(
                    (t) =>
                        t.originKind.equals(kOriginKindFile) &
                        t.fileSourceId.equals(fileSourceId) &
                        (t.originKey.equals(canonicalKey) |
                            t.originKey.equals(legacyFileKey) |
                            t.originKey.equals(archiveKey)) &
                        t.startMs.equals(source.startMs),
                  )
                  ..orderBy([(t) => OrderingTerm.asc(t.id)])
                  ..limit(1))
                .get();
        return rows.isEmpty ? null : rows.first.trackId;
      }
      // 调用方未给 fileSourceId：回退按 originKey/path 匹配（保持旧行为）。
      final key = source.originKey.isNotEmpty
          ? source.originKey
          : legacyFileKey;
      final rows =
          await (_db.select(_db.trackSources)
                ..where(
                  (t) =>
                      t.originKind.equals(kOriginKindFile) &
                      (t.originKey.equals(key) |
                          t.originKey.equals(archiveKey)) &
                      t.startMs.equals(source.startMs),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)])
                ..limit(1))
              .get();
      return rows.isEmpty ? null : rows.first.trackId;
    }
    if (pluginId.isEmpty || pluginId == kLocalPluginId) return null;
    final query = _db.select(_db.trackSources);
    final key = source.sourceKey;
    if (key != null && key.isNotEmpty) {
      query.where(
        (t) =>
            t.originKind.equals(kOriginKindPlugin) &
            t.sourceKey.equals(key) &
            t.externalId.equals(source.id),
      );
    } else {
      query.where(
        (t) =>
            t.originKind.equals(kOriginKindPlugin) &
            t.pluginId.equals(pluginId) &
            t.externalId.equals(source.id),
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

    // 展示字段只补空，不覆盖已有值；规范实体同步补齐。
    final title = _preferNonEmpty(existing.title, incoming.title);
    final artists = existing.artists.isNotEmpty
        ? existing.artists
        : incoming.artists;
    final album = _preferNonEmpty(existing.album, incoming.album);
    final artwork = _preferNonEmpty(existing.artwork, incoming.artwork);
    final genre = _preferNonEmpty(existing.genre, incoming.genre);
    final releaseDate = _preferNonEmpty(
      existing.releaseDate,
      incoming.releaseDate,
    );
    final duration =
        existing.duration ??
        incoming.duration ??
        (existing.duration == null && incoming.duration == null
            ? null
            : incoming.duration);

    final albumId = album.trim().isEmpty
        ? null
        : existing.albumId ??
              await _resolveAlbum(
                album: album,
                artists: artists,
                year: existing.year ?? incoming.year,
                now: now,
              );
    final artworkId = artwork.trim().isEmpty
        ? null
        : existing.albumId != null && existing.artwork == artwork
        ? await _artworkIdOfTrack(existing)
        : await _resolveArtwork(artwork, now);
    final genreId = genre.trim().isEmpty ? null : await _resolveGenre(genre);

    await (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
      TracksCompanion(
        title: Value(title),
        sortTitle: Value(title),
        titleSortKey: Value(nameNormOf(title)),
        albumId: Value(albumId ?? merged.albumId),
        year: Value(
          merged.year ??
              existing.year ??
              incoming.year ??
              _parseYear(releaseDate),
        ),
        durationMs: Value(duration?.inMilliseconds ?? 0),
        composer: Value(_preferNullable(existing.composer, incoming.composer)),
        lyricist: Value(_preferNullable(existing.lyricist, incoming.lyricist)),
        artworkId: Value(artworkId),
        updatedAt: Value(now),
      ),
    );
    await _syncTrackArtists(trackId, artists);
    await _syncTrackGenre(trackId, genreId);

    // 追加这次带来的全部来源（同 identity 已存在则跳过）。
    // 注意要查库而不是看合并后的内存对象：incoming 的来源本来就在 merged 里，
    // 需要判断的是它是否「已经在库里」。
    final existingIdentities = {
      for (final s in existing.trackSources) s.identity,
    };
    var nextPriority = existing.trackSources.length;
    for (final incomingSource in incoming.trackSources) {
      final sourceIdentity = _sourceIdentity(incomingSource);
      if (existingIdentities.contains(sourceIdentity)) continue;
      await _insertSource(trackId, incomingSource, nextPriority++);
      existingIdentities.add(sourceIdentity);
    }
    await _refreshSearchKeys(trackId, merged);
    return merged;
  }

  /// 生成进程内唯一的 uid：同名同歌手的不同来源、同毫秒连续创建也不会撞
  /// `tracks.uid` 唯一约束。
  static int _uidSeq = 0;

  static String _uniqueTrackUid(Track track) {
    final source = track.primarySource;
    final identity = source == null ? '' : _sourceIdentity(source);
    return newUid(
      'track:$identity:${track.title}:${track.artists.join('/')}'
      ':${DateTime.now().microsecondsSinceEpoch}:${_uidSeq++}',
    );
  }

  Future<int> _insertTrack(Track track) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final albumId = track.album.trim().isEmpty
        ? null
        : await _resolveAlbum(
            album: track.album,
            artists: track.artists,
            year: track.year ?? _parseYear(track.releaseDate),
            now: now,
          );
    final artworkId = track.artwork.trim().isEmpty
        ? null
        : await _resolveArtwork(track.artwork, now);
    final id = await _db
        .into(_db.tracks)
        .insert(
          TracksCompanion.insert(
            uid: _uniqueTrackUid(track),
            title: track.title,
            sortTitle: Value(track.title),
            titleSortKey: Value(nameNormOf(track.title)),
            albumId: Value(albumId),
            year: Value(track.year ?? _parseYear(track.releaseDate)),
            durationMs: Value(track.duration?.inMilliseconds ?? 0),
            composer: Value(track.composer),
            lyricist: Value(track.lyricist),
            artworkId: Value(artworkId),
            createdAt: now,
            updatedAt: now,
          ),
        );
    await _syncTrackArtists(id, track.artists);
    await _syncTrackGenre(
      id,
      track.genre.trim().isEmpty
          ? null
          : await _resolveGenre(track.genre.trim()),
    );
    for (final (index, source) in track.trackSources.indexed) {
      await _insertSource(id, source, index);
    }
    await _refreshSearchKeys(id, track);
    return id;
  }

  Future<void> _insertSource(
    int trackId,
    TrackSource source,
    int priority,
  ) async {
    if (source.originKind == kOriginKindFile ||
        source.pluginId == kLocalPluginId) {
      await _insertFileSource(trackId, source, priority);
      return;
    }
    await _insertPluginSource(trackId, source, priority);
  }

  Future<void> _insertPluginSource(
    int trackId,
    TrackSource source,
    int priority,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final pluginId = source.pluginId ?? '';
    await _ensurePluginRow(pluginId, now);
    final identity = _sourceIdentity(source);
    final existing =
        await (_db.select(_db.trackSources)..where(
              (t) =>
                  t.trackId.equals(trackId) &
                  t.originKind.equals(kOriginKindPlugin) &
                  t.originKey.equals(identity),
            ))
            .get();
    if (existing.isNotEmpty) return;
    final sourcePk = await _db
        .into(_db.trackSources)
        .insert(
          TrackSourcesCompanion.insert(
            trackId: trackId,
            originKind: kOriginKindPlugin,
            pluginId: Value(pluginId.isEmpty ? null : pluginId),
            externalId: Value(source.id),
            sourceKey: Value(source.sourceKey),
            originKey: identity,
            priority: Value(priority),
            payloadJson: Value(rawToStorage(source)),
            addedAt: now,
          ),
        );
    await _insertVariants(sourcePk, source.variants);
  }

  Future<void> _insertFileSource(
    int trackId,
    TrackSource source,
    int priority,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final path = source.filePath ?? source.id;
    if (path.isEmpty) return;
    final fileSourceId =
        source.fileSourceId ?? await _ensureDefaultFileSource(now);
    final fileId = source.fileId ?? await _upsertFile(fileSourceId, path, now);
    // 扫描器产出的文件来源使用 `file:<fileSourceId>:<path>`（跨文件源同路径
    // 互不冲突）；本地归档（pluginId=local）保持 `local:<path>` 的旧 identity，
    // 避免改变收藏/队列关联。
    final isArchive = source.pluginId == kLocalPluginId;
    final legacyFileKey = _fileOriginKey(path);
    final archiveKey = '$kLocalIdentityPrefix$path';
    final originKey = isArchive
        ? archiveKey
        : _fileOriginKey(path, fileSourceId: fileSourceId);
    // 查重带上 fileSourceId，并兼容旧格式 `file:<path>` / `local:<path>` 行；
    // 本地归档保持旧行为：只按 `local:<path>` 匹配，不限 fileSourceId。
    final existingQuery = _db.select(_db.trackSources)
      ..where(
        (t) =>
            t.trackId.equals(trackId) &
            t.originKind.equals(kOriginKindFile) &
            t.startMs.equals(source.startMs) &
            (isArchive
                ? t.originKey.equals(archiveKey)
                : (t.fileSourceId.equals(fileSourceId) &
                      (t.originKey.equals(originKey) |
                          t.originKey.equals(legacyFileKey) |
                          t.originKey.equals(archiveKey)))),
      )
      ..orderBy([(t) => OrderingTerm.asc(t.id)]);
    final existing = await existingQuery.get();
    if (existing.isNotEmpty) {
      // 已有同来源：更新可能变化的元数据（CUE 结束时间、质量分），并把旧格式
      // origin_key 规范化为带 fileSourceId 的格式。同曲目下若有重复命中行，
      // 保留第一条、删除其余，避免更新 fileId 时撞部分唯一索引。
      final target = existing.first;
      for (final dup in existing.skip(1)) {
        await (_db.delete(
          _db.trackSources,
        )..where((t) => t.id.equals(dup.id))).go();
      }
      // 部分唯一索引 idx_source_file_unique 覆盖 (file_source_id, file_id,
      // start_ms)：若目标 fileId 已被别的行占用，就不改 fileId，只更新键。
      final conflict =
          await (_db.select(_db.trackSources)..where(
                (t) =>
                    t.id.equals(target.id).not() &
                    t.originKind.equals(kOriginKindFile) &
                    t.fileSourceId.equals(fileSourceId) &
                    t.fileId.equals(fileId) &
                    t.startMs.equals(source.startMs),
              ))
              .get();
      final canUpdateFileId = conflict.isEmpty;
      await (_db.update(
        _db.trackSources,
      )..where((t) => t.id.equals(target.id))).write(
        TrackSourcesCompanion(
          fileSourceId: Value(fileSourceId),
          fileId: canUpdateFileId ? Value(fileId) : const Value.absent(),
          originKey: Value(originKey),
          endMs: Value(source.endMs),
          cuePath: Value(source.cuePath),
          qualityScore: Value(source.qualityScore),
          lastSeenAt: Value(now),
        ),
      );
      return;
    }
    await _db
        .into(_db.trackSources)
        .insert(
          TrackSourcesCompanion.insert(
            trackId: trackId,
            originKind: kOriginKindFile,
            fileSourceId: Value(fileSourceId),
            fileId: Value(fileId),
            originKey: originKey,
            startMs: Value(source.startMs),
            endMs: Value(source.endMs),
            cuePath: Value(source.cuePath),
            qualityScore: Value(source.qualityScore),
            priority: Value(priority),
            payloadJson: const Value('{}'),
            addedAt: now,
            lastSeenAt: Value(now),
          ),
        );
  }

  Future<void> _insertVariants(int sourcePk, List<TrackVariant> list) async {
    // 同一档位只留一条：插件可能重复声明，唯一约束会让整次入库失败。
    final variants = <String, TrackVariant>{
      for (final v in list) v.qualityKey: v,
    }.values.toList(growable: false);
    if (variants.isEmpty) return;
    await _db.batch((batch) {
      batch.insertAll(_db.trackVariants, [
        for (final v in variants)
          TrackVariantsCompanion.insert(
            sourceId: sourcePk,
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

  /// 切换首选来源：把 [identity] 对应的来源排到最前，并失效相关缓存。
  ///
  /// 返回是否真的发生了切换。切换后播放层需要重新取链（缓存键带来源，
  /// 新旧来源不会互相污染，但音频缓存要按新来源重新生）。
  Future<bool> selectSource(int trackId, String identity) async {
    return _db.transaction(() async {
      final rows =
          await (_db.select(_db.trackSources)
                ..where((s) => s.trackId.equals(trackId))
                ..orderBy([
                  (s) => OrderingTerm.asc(s.priority),
                  (s) => OrderingTerm.asc(s.id),
                ]))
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
      final rowByIdentity = <String, int>{
        for (var i = 0; i < rows.length; i++)
          if (i < track.trackSources.length)
            track.trackSources[i].identity: rows[i].id,
      };
      for (var i = 0; i < ordered.length; i++) {
        final rowId = rowByIdentity[ordered[i].identity];
        if (rowId == null) continue;
        await (_db.update(_db.trackSources)..where((s) => s.id.equals(rowId)))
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
      _db.trackUserState,
    )..where((s) => s.trackId.equals(id))).getSingleOrNull();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (existing != null && existing.loved) return saved.track;
    final maxPos = await _db
        .customSelect(
          'SELECT COALESCE(MAX(favorite_position), -1) AS m '
          'FROM track_user_state WHERE loved = 1',
        )
        .map((r) => r.read<int>('m'))
        .getSingle();
    if (existing != null) {
      await (_db.update(
        _db.trackUserState,
      )..where((s) => s.trackId.equals(id))).write(
        TrackUserStateCompanion(
          loved: const Value(true),
          favoritePosition: Value(maxPos + 1),
          updatedAt: Value(now),
        ),
      );
    } else {
      await _db
          .into(_db.trackUserState)
          .insert(
            TrackUserStateCompanion.insert(
              trackId: Value(id),
              loved: const Value(true),
              favoritePosition: Value(maxPos + 1),
              createdAt: now,
              updatedAt: now,
            ),
          );
    }
    return saved.track;
  }

  Future<bool> toggleFavorite(Track track) async {
    final id = track.id ?? (await save(track)).track.id;
    if (id == null) return false;
    final existing = await (_db.select(
      _db.trackUserState,
    )..where((s) => s.trackId.equals(id))).getSingleOrNull();
    if (existing != null && existing.loved) {
      await (_db.update(
        _db.trackUserState,
      )..where((s) => s.trackId.equals(id))).write(
        const TrackUserStateCompanion(
          loved: Value(false),
          favoritePosition: Value(null),
        ),
      );
      return false;
    }
    await addFavorite(track);
    return true;
  }

  Future<void> removeFavorite(int trackId) async {
    await (_db.update(
      _db.trackUserState,
    )..where((s) => s.trackId.equals(trackId))).write(
      const TrackUserStateCompanion(
        loved: Value(false),
        favoritePosition: Value(null),
      ),
    );
  }

  Future<void> clearFavorites() async {
    await (_db.update(
      _db.trackUserState,
    )..where((s) => s.loved.equals(true))).write(
      const TrackUserStateCompanion(
        loved: Value(false),
        favoritePosition: Value(null),
      ),
    );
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
    final at = playedAt.millisecondsSinceEpoch;
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = await _db
        .into(_db.playHistory)
        .insert(
          PlayHistoryCompanion.insert(
            trackId: trackId,
            playedAt: at,
            listenedMs: Value(listened.inMilliseconds),
            validPlay: Value(validPlay),
            completed: Value(completed),
          ),
        );
    await _bumpUserStateOnPlay(trackId, at, now);
    return id;
  }

  Future<void> _bumpUserStateOnPlay(int trackId, int at, int now) async {
    await _db.customStatement(
      'INSERT INTO track_user_state(track_id, loved, favorite_position, '
      'rating, play_count, last_played_at, created_at, updated_at) '
      'VALUES (?, 0, NULL, NULL, 1, ?, ?, ?) '
      'ON CONFLICT(track_id) DO UPDATE SET '
      'play_count = play_count + 1, '
      'last_played_at = CASE WHEN last_played_at IS NULL OR '
      'last_played_at < excluded.last_played_at '
      'THEN excluded.last_played_at ELSE last_played_at END, '
      'updated_at = excluded.updated_at',
      [trackId, at, now, now],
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

  /// 把曲目的全部来源 identity 记入内存索引。
  void _rememberSources(Track track, int trackId) {
    for (final source in track.trackSources) {
      _remember(_sourceIdentity(source), trackId);
    }
  }

  // ---- 实体解析 ----

  Future<int> _ensurePluginRow(String pluginId, int now) async {
    final id = pluginId.isEmpty ? 'legacy' : pluginId;
    await _db.customStatement(
      'INSERT OR IGNORE INTO plugins(id, payload, enabled, position) '
      'VALUES (?, ?, 1, (SELECT COALESCE(MAX(position), -1) + 1 FROM plugins))',
      [id, jsonEncode(placeholderPluginPayload(id))],
    );
    return _lastInsertId();
  }

  Future<int> _ensureDefaultFileSource(int now) async {
    final rows = await _db
        .customSelect(
          "SELECT id FROM file_sources WHERE kind = 'local' ORDER BY id LIMIT 1",
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      "INSERT INTO file_sources(uid, kind, name, root_path, config_json, "
      "credential_ref, enabled, priority, last_scan_at, created_at, updated_at) "
      "VALUES (?, 'local', '本地目录', '', '{}', NULL, 1, 0, NULL, ?, ?)",
      [newUid('file-source:local'), now, now],
    );
    return _lastInsertId();
  }

  Future<int> _upsertFile(int sourceId, String path, int now) async {
    final rows = await _db
        .customSelect(
          'SELECT id FROM files WHERE source_id = ? AND path = ? LIMIT 1',
          variables: [Variable.withInt(sourceId), Variable.withString(path)],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      "INSERT INTO files(source_id, path, size, mtime_ms, tag_hash, "
      "scan_state, scan_error, audio_json, fingerprint, last_seen_at) "
      "VALUES (?, ?, 0, 0, NULL, 'pending', NULL, NULL, NULL, ?)",
      [sourceId, path, now],
    );
    return _lastInsertId();
  }

  Future<int> _resolveArtist(String name, int now) async {
    final norm = nameNormOf(name);
    final key = norm.isEmpty ? name : norm;
    final rows = await _db
        .customSelect(
          'SELECT id FROM artists WHERE name_norm = ? LIMIT 1',
          variables: [Variable.withString(key)],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      'INSERT INTO artists(uid, name, sort_name, name_norm, artwork_id, '
      'created_at, updated_at) VALUES (?, ?, ?, ?, NULL, ?, ?)',
      [newUid('artist:$key'), name, name, key, now, now],
    );
    return _lastInsertId();
  }

  Future<void> _syncTrackArtists(int trackId, List<String> artists) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    // 替换曲目的主歌手关联，保持位置顺序。
    await (_db.delete(
      _db.trackArtists,
    )..where((a) => a.trackId.equals(trackId) & a.role.equals('main'))).go();
    final seen = <int>{};
    var position = 0;
    for (final raw in artists) {
      final name = raw.trim();
      if (name.isEmpty) continue;
      final artistId = await _resolveArtist(name, now);
      if (!seen.add(artistId)) continue;
      await _db.customStatement(
        'INSERT OR IGNORE INTO track_artists(track_id, artist_id, role, '
        "position) VALUES (?, ?, 'main', ?)",
        [trackId, artistId, position++],
      );
    }
  }

  Future<int> _resolveAlbum({
    required String album,
    required List<String> artists,
    int? year,
    required int now,
  }) async {
    final titleNorm = nameNormOf(album);
    final artistNorm = nameNormOf(artists.join('|'));
    final rows = await _db
        .customSelect(
          'SELECT id FROM albums WHERE title_norm = ? AND artist_norm = ? LIMIT 1',
          variables: [
            Variable.withString(titleNorm),
            Variable.withString(artistNorm),
          ],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      'INSERT INTO albums(uid, title, title_norm, artist_norm, year, '
      'artwork_id, created_at, updated_at) VALUES (?, ?, ?, ?, ?, NULL, ?, ?)',
      [
        newUid('album:$titleNorm:$artistNorm'),
        album,
        titleNorm,
        artistNorm,
        year,
        now,
        now,
      ],
    );
    return _lastInsertId();
  }

  Future<int> _resolveGenre(String name) async {
    final rows = await _db
        .customSelect(
          'SELECT id FROM genres WHERE name = ? LIMIT 1',
          variables: [Variable.withString(name)],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement('INSERT INTO genres(name) VALUES (?)', [name]);
    return _lastInsertId();
  }

  Future<void> _syncTrackGenre(int trackId, int? genreId) async {
    await (_db.delete(
      _db.trackGenres,
    )..where((g) => g.trackId.equals(trackId))).go();
    if (genreId == null) return;
    await _db.customStatement(
      'INSERT OR IGNORE INTO track_genres(track_id, genre_id) VALUES (?, ?)',
      [trackId, genreId],
    );
  }

  Future<int> _resolveArtwork(String url, int now) async {
    final hash = artworkHashForUrl(url);
    final rows = await _db
        .customSelect(
          'SELECT id FROM artworks WHERE hash = ? LIMIT 1',
          variables: [Variable.withString(hash)],
        )
        .get();
    if (rows.isNotEmpty) return rows.first.read<int>('id');
    await _db.customStatement(
      "INSERT INTO artworks(hash, source, url, width, height, palette, "
      "cache_path, created_at) VALUES (?, 'remote', ?, NULL, NULL, NULL, '', ?)",
      [hash, url, now],
    );
    return _lastInsertId();
  }

  Future<int?> _artworkIdOfTrack(Track track) async {
    final rows = await _db
        .customSelect(
          'SELECT artwork_id FROM tracks WHERE id = ? LIMIT 1',
          variables: [Variable.withInt(track.id ?? -1)],
        )
        .get();
    return rows.isEmpty ? null : rows.first.readNullable<int>('artwork_id');
  }

  Future<int> _maxSourcePriority(int trackId) async {
    final rows = await _db
        .customSelect(
          'SELECT COALESCE(MAX(priority), -1) AS m FROM track_sources '
          'WHERE track_id = ?',
          variables: [Variable.withInt(trackId)],
        )
        .get();
    return rows.isEmpty ? -1 : rows.first.read<int>('m');
  }

  Future<int> _lastInsertId() async {
    final row = await _db
        .customSelect('SELECT last_insert_rowid() AS id')
        .getSingle();
    return row.read<int>('id');
  }

  // ---- 映射 ----

  Future<Track> _toTrack(TrackRow row, List<TrackSource> sources) async {
    // 歌手从规范实体读（按 position 顺序）。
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

    final albumRows = await _db
        .customSelect(
          'SELECT title FROM albums WHERE id = ? LIMIT 1',
          variables: [Variable.withInt(row.albumId ?? -1)],
        )
        .get();
    final album = albumRows.isEmpty
        ? ''
        : albumRows.first.read<String>('title');

    final genreRows = await _db
        .customSelect(
          'SELECT g.name AS name FROM track_genres tg '
          'JOIN genres g ON g.id = tg.genre_id '
          'WHERE tg.track_id = ? ORDER BY g.id ASC LIMIT 1',
          variables: [Variable.withInt(row.id)],
        )
        .get();
    final genre = genreRows.isEmpty ? '' : genreRows.first.read<String>('name');

    final artworkRows = await _db
        .customSelect(
          'SELECT url FROM artworks WHERE id = ? LIMIT 1',
          variables: [Variable.withInt(row.artworkId ?? -1)],
        )
        .get();
    final artwork = artworkRows.isEmpty
        ? ''
        : artworkRows.first.read<String>('url');

    return _trackFrom(
      row,
      sources: sources,
      artists: artists,
      album: album,
      genre: genre,
      artwork: artwork,
    );
  }

  /// 用已经查好的关联数据拼出一条 [Track]。
  static Track _trackFrom(
    TrackRow row, {
    required List<TrackSource> sources,
    required List<String> artists,
    required String album,
    required String genre,
    required String artwork,
  }) {
    return Track(
      id: row.id,
      uid: row.uid,
      title: row.title,
      artists: artists,
      album: album,
      artwork: artwork,
      duration: row.durationMs > 0
          ? Duration(milliseconds: row.durationMs)
          : null,
      genre: genre,
      releaseDate: row.year == null ? '' : '${row.year}',
      trackSources: sources,
      albumId: row.albumId,
      trackNo: row.trackNo,
      discNo: row.discNo,
      year: row.year,
      composer: row.composer,
      lyricist: row.lyricist,
    );
  }

  static String _sourceIdentity(TrackSource source) => source.identity;

  /// 文件来源的 origin_key：带 fileSourceId 时为 `file:<fileSourceId>:<path>`，
  /// 为空时回退旧格式 `file:<path>`（兼容旧调用方）。
  static String _fileOriginKey(String path, {int? fileSourceId}) =>
      fileSourceId == null ? 'file:$path' : 'file:$fileSourceId:$path';

  static String _preferNonEmpty(String existing, String incoming) =>
      existing.trim().isNotEmpty ? existing : incoming;

  static String? _preferNullable(String? existing, String? incoming) {
    final left = (existing ?? '').trim();
    if (left.isNotEmpty) return existing;
    final right = (incoming ?? '').trim();
    return right.isEmpty ? existing : incoming;
  }
}

/// 从发行日期字符串里提取 4 位年份。
int? _parseYear(String releaseDate) {
  final match = RegExp(r'(\d{4})').firstMatch(releaseDate);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  if (year == null || year < 1000 || year > 9999) return null;
  return year;
}
