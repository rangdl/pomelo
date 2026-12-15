import 'package:drift/drift.dart';

/// 表定义。字段语义与 `docs/local-library-plan.md` §3.1 对应。
///
/// 设计要点：
/// - `tracks` 只存展示字段，本地 id 是唯一事实；
/// - `track_sources` 一歌多源，`raw` 是插件原始条目（仅 compat 读写）；
/// - `track_search_keys` 是归一化派生键，模糊匹配靠它的索引裁剪候选；
/// - `snapshots` / `plugins` 存整条 JSON，避免拆 30+ 嵌套字段。

/// 本地媒体库实体。
@DataClassName('TrackRow')
class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();

  TextColumn get title => text()();

  /// JSON 数组，如 `["周杰伦"]`。
  TextColumn get artists => text()();

  TextColumn get album => text().withDefault(const Constant(''))();

  TextColumn get artwork => text().withDefault(const Constant(''))();

  TextColumn get genre => text().withDefault(const Constant(''))();

  TextColumn get releaseDate => text().withDefault(const Constant(''))();

  /// 可空：部分插件不返回时长。
  IntColumn get durationMs => integer().nullable()();

  IntColumn get createdAt => integer()();

  IntColumn get updatedAt => integer()();
}

/// 播放来源。一条 Track 可有多条。
@DataClassName('TrackSourceRow')
class TrackSources extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  TextColumn get pluginId => text()();

  /// MusicFree / LX 没有 sourceKey，留空。
  TextColumn get sourceKey => text().nullable()();

  TextColumn get sourceId => text()();

  /// 插件原始条目 JSON。仅 compat 层读写，可丢弃。
  TextColumn get raw => text().withDefault(const Constant('{}'))();

  /// 命中方式：exact / rule / scored / new。
  TextColumn get matchKind => text().withDefault(const Constant('new'))();

  /// 打分匹配时的分数，便于回溯误合并。
  RealColumn get matchScore => real().nullable()();

  /// 来源优先级，0 最高。播放时按此顺序选源。
  IntColumn get priority => integer().withDefault(const Constant(0))();

  IntColumn get createdAt => integer()();
}

/// 来源下的音质档位。
@DataClassName('TrackVariantRow')
class TrackVariants extends Table {
  IntColumn get id => integer().autoIncrement()();

  IntColumn get sourcePk =>
      integer().references(TrackSources, #id, onDelete: KeyAction.cascade)();

  /// 128k / 320k / flac / flac24bit。
  TextColumn get qualityKey => text()();

  IntColumn get bitrate => integer().nullable()();

  IntColumn get sampleRate => integer().nullable()();

  IntColumn get bitDepth => integer().nullable()();

  TextColumn get format => text().nullable()();

  BoolColumn get available => boolean().withDefault(const Constant(true))();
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

/// 收藏 / 历史。
@DataClassName('LibraryEntryRow')
class LibraryEntries extends Table {
  /// favorite / history。
  TextColumn get kind => text()();

  IntColumn get trackId =>
      integer().references(Tracks, #id, onDelete: KeyAction.cascade)();

  IntColumn get position => integer()();

  IntColumn get playedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {kind, trackId};
}

/// 单行快照（**旧格式**，v2 及之前）。
///
/// 播放队列与位置已拆到 [PlaybackQueue] / [PlaybackCursors]：
/// 位置每秒变化一次，整份 JSON 重写太浪费。这张表只为两件事保留——
/// 1. v2 → v3 的迁移源；
/// 2. 回退旧版本 App 时还能读到播放上下文。
///
/// **运行时不再写它**；只有 `JsonToSqliteMigrator` 会在首次升级时写一行，
/// 由 `loadPlaybackSnapshot` 读到后回填到新表。
@DataClassName('SnapshotRow')
class Snapshots extends Table {
  /// 目前只有 `playback`。
  TextColumn get kind => text()();

  /// `PlaybackSnapshot.toJson()` 的 JSON。
  TextColumn get payload => text()();

  @override
  Set<Column> get primaryKey => {kind};
}

/// 播放队列：一条记录一首，按 [position] 升序。
///
/// 只在**队列结构变化**（加歌、删歌、排序、清空）时整体重写；
/// 播放位置的高频变化落在 [PlaybackCursors]，不碰这张表。
@DataClassName('PlaybackQueueRow')
class PlaybackQueue extends Table {
  /// 队列下标，0 开始连续。
  IntColumn get position => integer()();

  /// 曲目 JSON（`trackToJson()`）。
  TextColumn get trackJson => text()();

  @override
  Set<Column> get primaryKey => {position};
}

/// 播放游标：单行（[id] 恒为 1）。
///
/// 拆出来的唯一理由：它每秒变一次，而队列几乎不变。写它只动 4 个整数，
/// 不序列化任何 JSON。
@DataClassName('PlaybackCursorRow')
class PlaybackCursors extends Table {
  /// 单行表哨兵值，恒为 1。
  IntColumn get id => integer()();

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

/// 听歌统计：按天 + 曲目聚合。
///
/// 只在**有效播放**时累加：累计播放 ≥ 30 秒或 ≥ 曲目时长 50%（取较小值），
/// 试听/截断（`looksTruncated`）不计入 `plays`，但 `playedMs` 照常累计。
/// 只保留最近 35 天（`pruneListeningStats`），避免无限增长。
@DataClassName('ListeningStatRow')
class ListeningStats extends Table {
  /// 本地日期 `YYYY-MM-DD`。
  TextColumn get day => text()();

  /// 曲目本地 id；未入库曲目为 0（只累计总量，不参与 Top 曲目）。
  IntColumn get trackId => integer().withDefault(const Constant(0))();

  /// 该日该曲的有效播放次数。
  IntColumn get plays => integer().withDefault(const Constant(0))();

  /// 该日该曲累计播放时长（毫秒）。
  IntColumn get playedMs => integer().withDefault(const Constant(0))();

  /// 最近一次播放时间（毫秒时间戳）。
  IntColumn get lastPlayedAt => integer().nullable()();

  @override
  Set<Column> get primaryKey => {day, trackId};
}

/// 迁移标记与杂项。
@DataClassName('MetaRow')
class Meta extends Table {
  TextColumn get key => text()();

  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}
