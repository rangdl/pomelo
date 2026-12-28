import 'package:drift/drift.dart';

/// 表定义。字段语义与 `docs/local-library-model-refactor.md` §2（schema v7）对应。
///
/// 设计要点：
/// - 来源只有两类：插件（`origin_kind='plugin'`）与宿主内置文件源
///   （`origin_kind='file'`），统一挂在 `track_sources`；
/// - 曲目只存曲目自身字段，歌手 / 专辑 / 流派 / 封面拆成规范实体表，
///   浏览与搜索全部基于规范实体；
/// - `track_sources.payload_json` 是插件原始条目（仅 compat 读写），
///   文件来源为空；
/// - `track_search_keys` 是归一化派生键，模糊匹配靠它的索引裁剪候选；
/// - `plugins` 存整条 JSON，避免拆 30+ 嵌套字段。

/// 本地媒体库曲目实体。
@DataClassName('TrackRow')
class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// 跨设备稳定标识（UUIDv4）。
  TextColumn get uid => text().unique()();

  TextColumn get title => text()();

  TextColumn get sortTitle => text().nullable()();

  /// 排序键（当前为归一化后的标题，拼音排序后续再补）。
  TextColumn get titleSortKey => text().withDefault(const Constant(''))();

  IntColumn get albumId => integer().nullable().references(
    Albums,
    #id,
    onDelete: KeyAction.setNull,
  )();

  IntColumn get trackNo => integer().nullable()();

  IntColumn get discNo => integer().nullable()();

  IntColumn get year => integer().nullable()();

  /// 0 表示未知时长。
  IntColumn get durationMs => integer().withDefault(const Constant(0))();

  TextColumn get composer => text().nullable()();

  TextColumn get lyricist => text().nullable()();

  IntColumn get artworkId => integer().nullable().references(
    Artworks,
    #id,
    onDelete: KeyAction.setNull,
  )();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();
}

/// 歌手实体。按归一化名唯一。
@DataClassName('ArtistRow')
class Artists extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uid => text().unique()();

  TextColumn get name => text()();

  TextColumn get sortName => text().nullable()();

  TextColumn get nameNorm => text().unique()();

  IntColumn get artworkId => integer().nullable().references(
    Artworks,
    #id,
    onDelete: KeyAction.setNull,
  )();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();
}

/// 专辑实体。按（归一化标题 + 归一化艺人）唯一。
@DataClassName('AlbumRow')
class Albums extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uid => text().unique()();

  TextColumn get title => text()();

  TextColumn get titleNorm => text()();

  TextColumn get artistNorm => text().withDefault(const Constant(''))();

  IntColumn get year => integer().nullable()();

  IntColumn get artworkId => integer().nullable().references(
    Artworks,
    #id,
    onDelete: KeyAction.setNull,
  )();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();

  @override
  List<Set<Column>> get uniqueKeys => [
    {titleNorm, artistNorm},
  ];
}

/// 曲目 ↔ 歌手。`role`：main / album_artist / composer / lyricist。
@DataClassName('TrackArtistRow')
class TrackArtists extends Table {
  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  IntColumn get artistId =>
      integer().references(Artists, #id, onDelete: KeyAction.cascade)();

  TextColumn get role => text().withDefault(const Constant('main'))();

  IntColumn get position => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {trackId, artistId, role};
}

/// 流派实体。
@DataClassName('GenreRow')
class Genres extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get name => text().unique()();
}

/// 曲目 ↔ 流派。
@DataClassName('TrackGenreRow')
class TrackGenres extends Table {
  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  IntColumn get genreId =>
      integer().references(Genres, #id, onDelete: KeyAction.cascade)();

  @override
  Set<Column> get primaryKey => {trackId, genreId};
}

/// 封面元数据。图片本体不进库，只存缓存路径。
@DataClassName('ArtworkRow')
class Artworks extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// 原图内容 sha256；URL 未知时用 sha256(url) 占位。
  TextColumn get hash => text().unique()();

  /// remote / embedded / file / server。
  TextColumn get source => text()();

  TextColumn get url => text().withDefault(const Constant(''))();

  IntColumn get width => integer().nullable()();

  IntColumn get height => integer().nullable()();

  TextColumn get palette => text().nullable()();

  TextColumn get cachePath => text().withDefault(const Constant(''))();

  IntColumn get createdAt => integer()();
}

/// 文件源配置（local / smb / webdav / nfs / sftp）。
@DataClassName('FileSourceRow')
class FileSources extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uid => text().unique()();

  TextColumn get kind => text()();

  TextColumn get name => text()();

  TextColumn get rootPath => text()();

  TextColumn get configJson => text().withDefault(const Constant('{}'))();

  TextColumn get credentialRef => text().nullable()();

  BoolColumn get enabled => boolean().withDefault(const Constant(true))();

  IntColumn get priority => integer().withDefault(const Constant(0))();

  IntColumn get lastScanAt => integer().nullable()();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();
}

/// 文件源扫描缓存（不进备份，恢复后重扫重建）。
@DataClassName('FileRow')
class Files extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get sourceId =>
      integer().references(FileSources, #id, onDelete: KeyAction.cascade)();

  TextColumn get path => text()();

  IntColumn get size => integer()();

  IntColumn get mtimeMs => integer()();

  TextColumn get tagHash => text().nullable()();

  /// pending / tagged / error。
  TextColumn get scanState => text().withDefault(const Constant('pending'))();

  TextColumn get scanError => text().nullable()();

  TextColumn get audioJson => text().nullable()();

  TextColumn get fingerprint => text().nullable()();

  IntColumn get lastSeenAt => integer()();

  @override
  List<Set<Column>> get uniqueKeys => [
    {sourceId, path},
  ];
}

/// 播放来源。一条 Track 可有多条：插件来源或文件来源。
@DataClassName('TrackSourceRow')
class TrackSources extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  /// plugin / file。
  TextColumn get originKind => text()();

  /// 插件来源的插件 id。卸载插件时置空（来源行保留但不可用）。
  TextColumn get pluginId =>
      text().nullable().references(Plugins, #id, onDelete: KeyAction.setNull)();

  /// 文件来源的文件源 id。
  IntColumn get fileSourceId => integer().nullable().references(
    FileSources,
    #id,
    onDelete: KeyAction.cascade,
  )();

  /// 文件来源的文件行 id。
  IntColumn get fileId => integer().nullable().references(
    Files,
    #id,
    onDelete: KeyAction.cascade,
  )();

  /// 插件条目 id（服务器 id / 在线 id）。
  TextColumn get externalId => text().nullable()();

  /// 音源 key（多源插件）；MusicFree / LX 为空。
  TextColumn get sourceKey => text().nullable()();

  /// 稳定标识：plugin → 现有 identity；file → `file:<path>`。
  TextColumn get originKey => text()();

  /// CUE 分轨起始毫秒。
  IntColumn get startMs => integer().withDefault(const Constant(0))();

  IntColumn get endMs => integer().nullable()();

  TextColumn get cuePath => text().nullable()();

  /// 选源评分（无损 / 码率 / 采样率 / 位深推导）。
  IntColumn get qualityScore => integer().withDefault(const Constant(0))();

  /// 来源优先级，0 最高。播放时按此顺序选源。
  IntColumn get priority => integer().withDefault(const Constant(0))();

  /// 插件原始条目 JSON。仅 compat 层读写；file 来源为空。
  ///
  /// Dart getter 叫 `payloadJson`，SQL 列名 `payload_json`。
  TextColumn get payloadJson =>
      text().named('payload_json').withDefault(const Constant('{}'))();

  IntColumn get addedAt => integer()();

  IntColumn get lastSeenAt => integer().nullable()();
}

/// 来源下的音质档位。
@DataClassName('TrackVariantRow')
class TrackVariants extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get sourceId =>
      integer().references(TrackSources, #id, onDelete: KeyAction.cascade)();

  /// 128k / 320k / flac / flac24bit。
  TextColumn get qualityKey => text()();

  IntColumn get bitrate => integer().nullable()();

  IntColumn get sampleRate => integer().nullable()();

  IntColumn get bitDepth => integer().nullable()();

  TextColumn get format => text().nullable()();

  BoolColumn get available => boolean().withDefault(const Constant(true))();

  /// 同一来源的同一档位只允许一行：重复插入会让选档结果不确定。
  @override
  List<Set<Column>> get uniqueKeys => [
    {sourceId, qualityKey},
  ];
}

/// 归一化派生键，与 `tracks` 一对一。模糊匹配的候选集从这里查。
@DataClassName('TrackSearchKeyRow')
class TrackSearchKeys extends Table {
  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  TextColumn get titleKey => text()();

  TextColumn get artistKey => text()();

  TextColumn get titleFirstChar => text()();

  IntColumn get durationMs => integer().nullable()();

  /// 版本标记，空串表示原版。用于硬否决。
  TextColumn get versionTag => text().withDefault(const Constant(''))();

  @override
  Set<Column> get primaryKey => {trackId};
}

/// 歌词版本。同一曲目可存多版，`is_active` 标记生效版本。
@DataClassName('LyricRow')
class Lyrics extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  TextColumn get format => text()();

  TextColumn get content => text()();

  TextColumn get contentHash => text()();

  /// `plugin:<id>` / embedded / file / manual。
  TextColumn get source => text()();

  IntColumn get offsetMs => integer().withDefault(const Constant(0))();

  RealColumn get confidence => real().withDefault(const Constant(1.0))();

  BoolColumn get isActive => boolean().withDefault(const Constant(true))();

  IntColumn get createdAt => integer()();

  @override
  List<Set<Column>> get uniqueKeys => [
    {trackId, format, source, contentHash},
  ];
}

/// 曲目用户状态：收藏 / 评分 / 播放次数 / 最近播放。
@DataClassName('TrackUserStateRow')
class TrackUserState extends Table {
  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  BoolColumn get loved => boolean().withDefault(const Constant(false))();

  IntColumn get favoritePosition => integer().nullable()();

  IntColumn get rating => integer().nullable()();

  IntColumn get playCount => integer().withDefault(const Constant(0))();

  IntColumn get lastPlayedAt => integer().nullable()();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();

  @override
  Set<Column> get primaryKey => {trackId};
}

/// 播放记录：一次播放一行，历史列表与听歌统计的共同数据源。
@DataClassName('PlayHistoryRow')
class PlayHistory extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  TextColumn get deviceId => text().nullable()();

  /// 本次播放开始时间（毫秒时间戳）。
  IntColumn get playedAt => integer()();

  /// 本次实际收听时长（毫秒）。
  IntColumn get listenedMs => integer().withDefault(const Constant(0))();

  /// 是否有效播放（≥30 秒或 ≥曲目时长 50%，截断不计）。
  BoolColumn get validPlay => boolean().withDefault(const Constant(false))();

  /// 是否正常播完（非截断）。
  BoolColumn get completed => boolean().withDefault(const Constant(false))();

  /// 是否已上报到平台。
  BoolColumn get scrobbled => boolean().withDefault(const Constant(false))();
}

/// 歌单。
@DataClassName('PlaylistRow')
class Playlists extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get uid => text().unique()();

  TextColumn get name => text()();

  /// static / smart（智能歌单后续再实现规则求值）。
  TextColumn get kind => text().withDefault(const Constant('static'))();

  TextColumn get rulesJson => text().nullable()();

  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();
}

/// 歌单曲目。
@DataClassName('PlaylistItemRow')
class PlaylistItems extends Table {
  IntColumn get playlistId =>
      integer().references(Playlists, #id, onDelete: KeyAction.cascade)();

  IntColumn get position => integer()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  IntColumn get addedAt => integer()();

  @override
  Set<Column> get primaryKey => {playlistId, position};
}

/// 集合条目收藏（歌单 / 专辑 / 歌手）：独立于曲目收藏的条目模型。
///
/// 只存条目身份、类型、标题、封面引用与重开详情所需的最小引用；
/// 曲目收藏仍由 `track_user_state.loved` 承载。
@DataClassName('CollectionFavoriteRow')
class CollectionFavorites extends Table {
  /// 全局稳定标识：本地 `local:<kind>:<id>`，插件 `plugin:<pluginId>:<kind>:<itemId>`。
  TextColumn get id => text()();

  /// playlist / album / artist。
  TextColumn get kind => text()();

  TextColumn get title => text()();

  /// 封面引用（URL / 本地路径）；空串表示无封面。
  TextColumn get cover => text().withDefault(const Constant(''))();

  /// 重开详情所需的引用（本地数字 id / 插件原始条目），JSON。
  TextColumn get refJson => text().withDefault(const Constant('{}'))();

  IntColumn get createdAt => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 播放队列：已入库曲目只存 `track_id`，未入库曲目暂存 `track_json`。
@DataClassName('PlaybackQueueItemRow')
class PlaybackQueueItems extends Table {
  /// 队列下标，0 开始连续。
  IntColumn get position => integer()();

  IntColumn get trackId => integer().nullable().references(
    Tracks,
    #id,
    onDelete: KeyAction.setNull,
  )();

  TextColumn get trackJson => text().nullable()();

  @override
  Set<Column> get primaryKey => {position};

  @override
  List<String> get customConstraints => const [
    'CHECK ((track_id IS NOT NULL) OR (track_json IS NOT NULL))',
  ];
}

/// 播放游标：单行（[id] 恒为 1）。
@DataClassName('PlaybackCursorRow')
class PlaybackCursors extends Table {
  /// 单行表哨兵值，恒为 1。
  IntColumn get id => integer().check(const CustomExpression('id = 1'))();

  /// 当前曲目在队列中的下标。
  IntColumn get queueIndex => integer()();

  /// 当前播放位置（毫秒）。
  IntColumn get positionMs => integer()();

  /// 引擎解析出的总时长（毫秒）；未知为 null。
  IntColumn get durationMs => integer().nullable()();

  /// `PlayMode.name`。
  TextColumn get mode => text()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 插件记录，整条 JSON。
@DataClassName('PluginRow')
class Plugins extends Table {
  TextColumn get id => text()();

  /// `PluginRecord.toJson()` 的 JSON。
  TextColumn get payload => text()();

  BoolColumn get enabled => boolean().withDefault(const Constant(true))();

  /// 列表顺序。用户可拖动排序，迁移与备份恢复都要原样保留。
  IntColumn get position => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

/// 迁移标记与杂项。
@DataClassName('MetaRow')
class Meta extends Table {
  TextColumn get key => text()();

  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}
