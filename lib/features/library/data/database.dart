import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'tables.dart';

part 'database.g.dart';

/// 本地媒体库数据库。
///
/// 只有「用户数据」进库：曲目、来源、档位、收藏/历史、播放快照、插件记录。
/// 缓存类（播放直链、封面文件、插件 KV）与设置仍然是 JSON 文件，见
/// `docs/local-library-plan.md` §9。
@DriftDatabase(
  tables: [
    Tracks,
    TrackSources,
    TrackVariants,
    TrackSearchKeys,
    LibraryEntries,
    Snapshots,
    PlaybackQueue,
    PlaybackCursors,
    Plugins,
    ListeningStats,
    Meta,
  ],
)
class LibraryDatabase extends _$LibraryDatabase {
  LibraryDatabase(super.e);

  /// 打开磁盘数据库。测试用 [LibraryDatabase.memory] 或直接传
  /// `NativeDatabase.memory()`。
  static Future<LibraryDatabase> open() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, 'library.sqlite'));
    return LibraryDatabase(_openConnection(file));
  }

  static QueryExecutor _openConnection(File file) {
    return NativeDatabase.createInBackground(file);
  }

  /// 内存库：单测与迁移测试用，不落盘。
  factory LibraryDatabase.memory() {
    return LibraryDatabase(NativeDatabase.memory());
  }

  @override
  int get schemaVersion => 4;

  /// 建表 + 索引。drift 的 `MigrationStrategy.onCreate` 默认按表定义建表，
  /// 这里额外补上手工索引（只在查询性能关键处建）。
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createIndexes();
    },
    onUpgrade: (m, from, to) async {
      // v1 → v2：插件表加 position（列表顺序）。老记录按 id 排序当顺序，
      // 与其原来的落盘顺序一致（plugins.json 是按插入顺序写的）。
      if (from < 2) {
        await m.addColumn(plugins, plugins.position);
        await customStatement(
          'UPDATE plugins SET position = '
          '(SELECT COUNT(*) FROM plugins AS p2 WHERE p2.id < plugins.id)',
        );
      }
      // v2 → v3：播放快照拆表（位置每秒变一次，整份 JSON 重写太浪费）。
      //
      // 旧行**保留不删**：回退旧版本的用户仍能读到自己的播放上下文
      // （与 docs/pitfalls.md §13 的教训一致——不要为了「干净」把旧数据
      // 变成不可回退）。新表的首次回填由 `loadPlaybackSnapshot` 的懒迁移
      // 负责，这里只建表：迁移里读 JSON 需要 Track 解析器，而数据库层
      // 不该依赖插件兼容层。
      if (from < 3) {
        await m.createTable(playbackQueue);
        await m.createTable(playbackCursors);
      }
      // v3 → v4：听歌统计（按天 + 曲目聚合）。
      if (from < 4) {
        await m.createTable(listeningStats);
      }
    },
  );

  Future<void> _createIndexes() async {
    // 精确匹配用的两条部分索引；sourceKey 是否为空决定查哪条。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_source_shared '
      'ON track_sources(source_key, source_id) WHERE source_key IS NOT NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_source_private '
      'ON track_sources(plugin_id, source_id) WHERE source_key IS NULL',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_title_key ON track_search_keys(title_key)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_first_char '
      'ON track_search_keys(title_first_char, duration_ms)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_library_order '
      'ON library_entries(kind, position)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_listening_day '
      'ON listening_stats(day)',
    );
  }
}
