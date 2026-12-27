import 'dart:convert';

import 'package:drift/drift.dart';

import '../domain/collection_favorite.dart';
import 'database.dart';

/// 集合条目收藏仓库：`collection_favorites` 表的读写。
///
/// 与曲目收藏（`track_user_state.loved`）分开：这里只存歌单 / 专辑 / 歌手的
/// 条目身份、类型、标题、封面引用与重开详情所需的最小引用。
class CollectionFavoriteRepository {
  CollectionFavoriteRepository(this._db);

  final LibraryDatabase _db;

  /// 全部收藏项，按收藏时间倒序（最新的在前）。
  Future<List<CollectionFavorite>> list() async {
    final rows =
        await (_db.select(_db.collectionFavorites)..orderBy([
              (r) => OrderingTerm.desc(r.createdAt),
              (r) => OrderingTerm.asc(r.id),
            ]))
            .get();
    final out = <CollectionFavorite>[];
    for (final row in rows) {
      final favorite = _fromRow(row);
      if (favorite != null) out.add(favorite);
    }
    return out;
  }

  /// 是否已收藏指定条目。
  Future<bool> contains(String id) async {
    final row = await (_db.select(
      _db.collectionFavorites,
    )..where((r) => r.id.equals(id))).getSingleOrNull();
    return row != null;
  }

  /// 写入或覆盖一条收藏（同 id 更新标题 / 封面 / 引用的最新值）。
  Future<void> save(CollectionFavorite favorite) async {
    await _db
        .into(_db.collectionFavorites)
        .insertOnConflictUpdate(_companion(favorite));
  }

  /// 取消收藏；不存在时无操作。
  Future<void> remove(String id) async {
    await (_db.delete(
      _db.collectionFavorites,
    )..where((r) => r.id.equals(id))).go();
  }

  /// 切换收藏状态：已存在则删除并返回 false，否则写入并返回 true。
  Future<bool> toggle(CollectionFavorite favorite) async {
    return _db.transaction(() async {
      final exists = await (_db.select(
        _db.collectionFavorites,
      )..where((r) => r.id.equals(favorite.id))).getSingleOrNull();
      if (exists != null) {
        await (_db.delete(
          _db.collectionFavorites,
        )..where((r) => r.id.equals(favorite.id))).go();
        return false;
      }
      await _db.into(_db.collectionFavorites).insert(_companion(favorite));
      return true;
    });
  }

  /// 清空某一类条目收藏（歌单 / 专辑 / 歌手）。
  Future<void> clearKind(CollectionFavoriteKind kind) async {
    await (_db.delete(
      _db.collectionFavorites,
    )..where((r) => r.kind.equals(kind.key))).go();
  }

  /// 清空全部条目收藏。
  Future<void> clear() async {
    await _db.delete(_db.collectionFavorites).go();
  }

  CollectionFavoritesCompanion _companion(CollectionFavorite favorite) {
    return CollectionFavoritesCompanion.insert(
      id: favorite.id,
      kind: favorite.kind.key,
      title: favorite.title,
      cover: Value(favorite.cover),
      refJson: Value(jsonEncode(favorite.ref)),
      createdAt: favorite.createdAt,
    );
  }

  static CollectionFavorite? _fromRow(CollectionFavoriteRow row) {
    final kind = CollectionFavoriteKind.fromKey(row.kind);
    if (kind == null) return null;
    return CollectionFavorite(
      id: row.id,
      kind: kind,
      title: row.title,
      cover: row.cover,
      ref: _decodeRef(row.refJson),
      createdAt: row.createdAt,
    );
  }

  static Map<String, Object?> _decodeRef(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const <String, Object?>{};
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return const <String, Object?>{};
      return {for (final entry in decoded.entries) '${entry.key}': entry.value};
    } catch (_) {
      return const <String, Object?>{};
    }
  }
}
