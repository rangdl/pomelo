import 'package:drift/drift.dart';

import 'database.dart';

/// 歌单仓库：`playlists` / `playlist_items` 的读写。
///
/// 设计约定：
/// - 删除是软删除（`deleted = 1`），`list` 默认过滤掉已删除歌单；
/// - 曲目位置从 0 连续编号；`addTrack` 重复添加同一曲目时**跳过**（保留
///   原有位置，不重复插入），需要调整位置请用 [reorder]；
/// - `removeTrack` / `reorder` / `clear` 后都会重排 position 为从 0 连续。
class PlaylistRepository {
  PlaylistRepository(this._db);

  final LibraryDatabase _db;

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  /// 进程内自增序号：同毫秒内连续创建同名歌单也能拿到不同的 uid。
  static int _uidSeq = 0;

  /// 生成唯一歌单 uid（seed 带名称、时间戳与自增序号，避免同名撞 UNIQUE）。
  static String _newPlaylistUid(String name) => newUid(
    'playlist:$name:${DateTime.now().microsecondsSinceEpoch}:${_uidSeq++}',
  );

  /// 新建歌单，返回行 id。
  Future<int> create({
    required String name,
    String kind = 'static',
    String? rulesJson,
  }) async {
    final now = _now();
    return _db
        .into(_db.playlists)
        .insert(
          PlaylistsCompanion.insert(
            uid: _newPlaylistUid(name),
            name: name,
            kind: Value(kind),
            rulesJson: Value(rulesJson),
            createdAt: now,
            updatedAt: now,
          ),
        );
  }

  /// 重命名歌单。
  Future<void> rename(int id, String name) async {
    await (_db.update(_db.playlists)..where((p) => p.id.equals(id))).write(
      PlaylistsCompanion(name: Value(name), updatedAt: Value(_now())),
    );
  }

  /// 更新智能歌单规则（写入 `rules_json` 并确保 `kind = 'smart'`）。
  Future<void> updateSmartRule(int id, String rulesJson) async {
    await (_db.update(_db.playlists)..where((p) => p.id.equals(id))).write(
      PlaylistsCompanion(
        kind: const Value('smart'),
        rulesJson: Value(rulesJson),
        updatedAt: Value(_now()),
      ),
    );
  }

  /// 软删除歌单（只置 `deleted = 1`，曲目项保留，后续可恢复）。
  Future<void> softDelete(int id) async {
    await (_db.update(_db.playlists)..where((p) => p.id.equals(id))).write(
      PlaylistsCompanion(deleted: const Value(true), updatedAt: Value(_now())),
    );
  }

  /// 列出歌单（默认不含已删除），按 id 升序。
  Future<List<PlaylistRow>> list({bool includeDeleted = false}) async {
    final query = _db.select(_db.playlists)
      ..orderBy([(p) => OrderingTerm.asc(p.id)]);
    if (!includeDeleted) {
      query.where((p) => p.deleted.equals(false));
    }
    return query.get();
  }

  /// 追加曲目到歌单末尾。
  ///
  /// 同一曲目已在该歌单里时**跳过**（不重复插入，也不移动原位置）——
  /// 保留用户之前的排序，避免误触「添加」打乱手动顺序。
  Future<void> addTrack(int playlistId, int trackId) async {
    await _db.transaction(() async {
      final exists =
          await (_db.select(_db.playlistItems)..where(
                (i) =>
                    i.playlistId.equals(playlistId) & i.trackId.equals(trackId),
              ))
              .get();
      if (exists.isNotEmpty) return;
      final maxPos = await _db
          .customSelect(
            'SELECT COALESCE(MAX(position), -1) AS m FROM playlist_items '
            'WHERE playlist_id = ?',
            variables: [Variable.withInt(playlistId)],
          )
          .map((r) => r.read<int>('m'))
          .getSingle();
      final now = _now();
      await _db
          .into(_db.playlistItems)
          .insert(
            PlaylistItemsCompanion.insert(
              playlistId: playlistId,
              position: maxPos + 1,
              trackId: trackId,
              addedAt: now,
            ),
          );
      await _touchPlaylist(playlistId, now);
    });
  }

  /// 从歌单移除曲目，并把剩余 position 重排为 0..n-1。
  Future<void> removeTrack(int playlistId, int trackId) async {
    await _db.transaction(() async {
      await (_db.delete(_db.playlistItems)..where(
            (i) => i.playlistId.equals(playlistId) & i.trackId.equals(trackId),
          ))
          .go();
      await _renumber(playlistId);
      await _touchPlaylist(playlistId, _now());
    });
  }

  /// 调整曲目顺序：把位置 [fromIndex] 的条目前移到 [toIndex]。
  Future<void> reorder(int playlistId, int fromIndex, int toIndex) async {
    await _db.transaction(() async {
      final rows =
          await (_db.select(_db.playlistItems)
                ..where((i) => i.playlistId.equals(playlistId))
                ..orderBy([(i) => OrderingTerm.asc(i.position)]))
              .get();
      if (fromIndex < 0 || fromIndex >= rows.length) return;
      if (rows.length <= 1) return;
      final target = toIndex.clamp(0, rows.length - 1);
      if (target == fromIndex) return;
      final ordered = [...rows];
      final moved = ordered.removeAt(fromIndex);
      ordered.insert(target, moved);
      await _rewriteItems(playlistId, ordered);
      await _touchPlaylist(playlistId, _now());
    });
  }

  /// 按 position 升序返回歌单内曲目 id。
  Future<List<int>> trackIds(int playlistId) async {
    final rows =
        await (_db.select(_db.playlistItems)
              ..where((i) => i.playlistId.equals(playlistId))
              ..orderBy([(i) => OrderingTerm.asc(i.position)]))
            .get();
    return [for (final r in rows) r.trackId];
  }

  /// 清空歌单内全部曲目。
  Future<void> clear(int playlistId) async {
    await _db.transaction(() async {
      await (_db.delete(
        _db.playlistItems,
      )..where((i) => i.playlistId.equals(playlistId))).go();
      await _touchPlaylist(playlistId, _now());
    });
  }

  // ---- 内部辅助 ----

  Future<void> _touchPlaylist(int playlistId, int now) async {
    await (_db.update(_db.playlists)..where((p) => p.id.equals(playlistId)))
        .write(PlaylistsCompanion(updatedAt: Value(now)));
  }

  /// 按现有 position 顺序重排为 0..n-1。
  Future<void> _renumber(int playlistId) async {
    final rows =
        await (_db.select(_db.playlistItems)
              ..where((i) => i.playlistId.equals(playlistId))
              ..orderBy([(i) => OrderingTerm.asc(i.position)]))
            .get();
    await _rewriteItems(playlistId, rows);
  }

  /// 整表重写某歌单的曲目项：先删后按给定顺序写入 0..n-1。
  ///
  /// 之所以整表重写而不是逐行 UPDATE：主键是 `(playlist_id, position)`，
  /// 往前挪动时直接 UPDATE 会撞上尚未挪走的旧 position，先删后插最稳妥
  ///（同一事务内完成）。
  Future<void> _rewriteItems(
    int playlistId,
    List<PlaylistItemRow> ordered,
  ) async {
    await (_db.delete(
      _db.playlistItems,
    )..where((i) => i.playlistId.equals(playlistId))).go();
    if (ordered.isEmpty) return;
    await _db.batch((batch) {
      batch.insertAll(_db.playlistItems, [
        for (var i = 0; i < ordered.length; i++)
          PlaylistItemsCompanion.insert(
            playlistId: playlistId,
            position: i,
            trackId: ordered[i].trackId,
            addedAt: ordered[i].addedAt,
          ),
      ]);
    });
  }
}
