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

/// 单行快照（播放队列 + 位置）。
@DataClassName('SnapshotRow')
class Snapshots extends Table {
  /// 目前只有 `playback`。
  TextColumn get kind => text()();

  /// `PlaybackSnapshot.toJson()` 的 JSON。
  TextColumn get payload => text()();

  @override
  Set<Column> get primaryKey => {kind};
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
