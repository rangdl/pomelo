import 'dart:convert';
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
    Favorites,
    PlayHistory,
    Snapshots,
    PlaybackQueue,
    PlaybackCursors,
    Plugins,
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
    return NativeDatabase.createInBackground(file, setup: _enableForeignKeys);
  }

  static void _enableForeignKeys(dynamic db) {
    db.execute('PRAGMA foreign_keys = ON');
  }

  /// 内存库：单测与迁移测试用，不落盘。
  factory LibraryDatabase.memory() {
    return LibraryDatabase(NativeDatabase.memory(setup: _enableForeignKeys));
  }

  @override
  int get schemaVersion => 6;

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
      // v4 → v5：收藏/历史拆表 + 播放记录。
      //
      // 只丢弃不符合新版结构的数据，符合的保留：
      // - library_entries 的 favorite 行 → favorites（position / created_at 迁移）；
      // - history 行缺收听时长与有效播放字段 → 丢弃；
      // - listening_stats 是按天聚合桶，没有逐次播放记录 → 丢弃；
      // - playback_queue 的旧 trackJson 若仍能按新格式解析则保留，否则丢弃。
      if (from < 5) {
        await m.createTable(favorites);
        await m.createTable(playHistory);
        // library_entries 只在 v1–v4 存在，且之前失败的迁移可能已经把它
        // 删掉了（后台连接上的迁移不是原子的，执行到一半的状态会留在库里），
        // 回填与删表都必须先确认表存在，否则迁移抛异常 → runApp 不执行 →
        // 启动白屏。
        if (await _tableExists('library_entries')) {
          await customStatement(
            'INSERT OR IGNORE INTO favorites(track_id, position, created_at) '
            'SELECT track_id, position, COALESCE(played_at, 0) '
            'FROM library_entries WHERE kind = \'favorite\'',
          );
          await customStatement('DROP TABLE library_entries');
        }
        // listening_stats 只在 v4 存在：v3 直接升 v5 的库从未有过这张表
        //（from < 4 的建表块已随 v5 重构移除），无条件 DROP 会把迁移炸掉。
        await customStatement('DROP TABLE IF EXISTS listening_stats');
        // 旧队列快照里的曲目若不符合新格式（id 不是本地数字 id 等），丢弃该行。
        final queueRows = await customSelect(
          'SELECT position, track_json FROM playback_queue ORDER BY position',
        ).get();
        final kept = <String>[];
        for (final row in queueRows) {
          final raw = row.read<String>('track_json');
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map &&
                decoded['trackSources'] is List &&
                (decoded['id'] == null || decoded['id'] is int)) {
              kept.add(raw);
            }
          } catch (_) {
            // 不符合新格式，丢弃。
          }
        }
        await customStatement('DELETE FROM playback_queue');
        for (var i = 0; i < kept.length; i++) {
          await customStatement(
            'INSERT INTO playback_queue(position, track_json) VALUES (?, ?)',
            [i, kept[i]],
          );
        }
      }
      // v5 → v6：同一来源的同一音质档位只留一行，并加唯一索引。
      // 表定义里已有 uniqueKeys（新库建表即生效），老库只能靠索引补齐。
      if (from < 6) {
        await customStatement(
          'DELETE FROM track_variants WHERE id NOT IN ('
          'SELECT MIN(id) FROM track_variants GROUP BY source_pk, quality_key)',
        );
        await customStatement(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_variant_unique '
          'ON track_variants(source_pk, quality_key)',
        );
      }
    },
  );

  /// 表是否存在。迁移要兼容「老版本没有这张表」与「上次迁移执行到一半
  /// 留下的残留状态」两种情况，任何对旧表的读写前都先确认。
  Future<bool> _tableExists(String name) async {
    final rows = await customSelect(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      variables: [Variable.withString(name)],
    ).get();
    return rows.isNotEmpty;
  }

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
      'CREATE INDEX IF NOT EXISTS idx_favorites_order ON favorites(position)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_history_recent '
      'ON play_history(played_at DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_history_track '
      'ON play_history(track_id, played_at DESC)',
    );
  }
}
