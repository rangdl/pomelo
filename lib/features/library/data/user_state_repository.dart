import 'package:drift/drift.dart';

import 'database.dart';

/// 曲目用户状态仓库：`track_user_state` 表的收藏 / 评分 / 播放统计读写。
///
/// 与 `TrackLibraryRepository` 的收藏语义保持一致：
/// - 新收藏的 `favoritePosition` 取当前最大位置 + 1（或显式指定）；
/// - 取消收藏时 `favoritePosition` 置 null；
/// - 行不存在时按需创建，`createdAt` 只在创建时写一次，`updatedAt` 每次
///   变更刷新。
class UserStateRepository {
  UserStateRepository(this._db);

  final LibraryDatabase _db;

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  /// 读取曲目用户状态；没有记录时返回 null。
  Future<TrackUserStateRow?> get(int trackId) async {
    return (_db.select(
      _db.trackUserState,
    )..where((s) => s.trackId.equals(trackId))).getSingleOrNull();
  }

  /// 设置收藏状态。
  ///
  /// [position] 仅在新收藏时作为显式位置；未指定则排到收藏列表末尾
  /// （`MAX(favorite_position) + 1`）。已收藏状态下再次调用且未指定位置时
  /// 保留原位置；取消收藏时 `favoritePosition` 置 null。
  Future<void> setLoved(int trackId, bool loved, {int? position}) async {
    final now = _now();
    await _db.transaction(() async {
      final existing = await (_db.select(
        _db.trackUserState,
      )..where((s) => s.trackId.equals(trackId))).getSingleOrNull();
      if (!loved) {
        if (existing == null) return;
        await (_db.update(
          _db.trackUserState,
        )..where((s) => s.trackId.equals(trackId))).write(
          TrackUserStateCompanion(
            loved: const Value(false),
            favoritePosition: const Value(null),
            updatedAt: Value(now),
          ),
        );
        return;
      }

      int? targetPosition = position;
      if (targetPosition == null) {
        if (existing != null &&
            existing.loved &&
            existing.favoritePosition != null) {
          targetPosition = existing.favoritePosition;
        } else {
          final maxPos = await _db
              .customSelect(
                'SELECT COALESCE(MAX(favorite_position), -1) AS m '
                'FROM track_user_state WHERE loved = 1',
              )
              .map((r) => r.read<int>('m'))
              .getSingle();
          targetPosition = maxPos + 1;
        }
      }

      if (existing == null) {
        await _db
            .into(_db.trackUserState)
            .insert(
              TrackUserStateCompanion.insert(
                trackId: Value(trackId),
                loved: const Value(true),
                favoritePosition: Value(targetPosition),
                createdAt: now,
                updatedAt: now,
              ),
            );
      } else {
        await (_db.update(
          _db.trackUserState,
        )..where((s) => s.trackId.equals(trackId))).write(
          TrackUserStateCompanion(
            loved: const Value(true),
            favoritePosition: Value(targetPosition),
            updatedAt: Value(now),
          ),
        );
      }
    });
  }

  /// 设置评分；传 null 表示清除评分。行不存在时会创建。
  ///
  /// 评分取值 1–5；超出范围视为调用方错误，直接抛 [ArgumentError]。
  Future<void> setRating(int trackId, int? rating) async {
    if (rating != null && (rating < 1 || rating > 5)) {
      throw ArgumentError.value(rating, 'rating', '评分必须是 1–5 或 null');
    }
    final now = _now();
    await _db.transaction(() async {
      final existing = await (_db.select(
        _db.trackUserState,
      )..where((s) => s.trackId.equals(trackId))).getSingleOrNull();
      if (existing == null) {
        await _db
            .into(_db.trackUserState)
            .insert(
              TrackUserStateCompanion.insert(
                trackId: Value(trackId),
                rating: Value(rating),
                createdAt: now,
                updatedAt: now,
              ),
            );
        return;
      }
      await (_db.update(
        _db.trackUserState,
      )..where((s) => s.trackId.equals(trackId))).write(
        TrackUserStateCompanion(rating: Value(rating), updatedAt: Value(now)),
      );
    });
  }

  /// 记一次播放：`playCount + 1`，`lastPlayedAt` 取较大值（乱序到达的
  /// 旧播放时间不会倒退最近播放），并维护 `updatedAt`。
  Future<void> touchPlayed(int trackId, int playedAtMs) async {
    final now = _now();
    await _db.transaction(() async {
      await _db.customStatement(
        'INSERT OR IGNORE INTO track_user_state(track_id, loved, '
        'favorite_position, rating, play_count, last_played_at, created_at, '
        'updated_at) VALUES (?, 0, NULL, NULL, 0, NULL, ?, ?)',
        [trackId, now, now],
      );
      await _db.customUpdate(
        'UPDATE track_user_state SET '
        'play_count = play_count + 1, '
        'last_played_at = CASE '
        '  WHEN last_played_at IS NULL OR last_played_at < ? THEN ? '
        '  ELSE last_played_at END, '
        'updated_at = ? '
        'WHERE track_id = ?',
        variables: [
          Variable.withInt(playedAtMs),
          Variable.withInt(playedAtMs),
          Variable.withInt(now),
          Variable.withInt(trackId),
        ],
        updates: {_db.trackUserState},
      );
    });
  }

  /// 收藏曲目 id 列表，按 `favoritePosition` 升序（空位置排最后）。
  Future<List<int>> lovedTrackIds() async {
    final rows = await _db
        .customSelect(
          'SELECT track_id FROM track_user_state WHERE loved = 1 '
          'ORDER BY CASE WHEN favorite_position IS NULL THEN 1 ELSE 0 END, '
          'favorite_position ASC, track_id ASC',
        )
        .get();
    return [for (final r in rows) r.read<int>('track_id')];
  }

  /// 全部已评分曲目的评分（未评分的不在结果里）。
  Future<Map<int, int>> allRatings() async {
    final rows = await (_db.select(
      _db.trackUserState,
    )..where((s) => s.rating.isNotNull())).get();
    return {for (final r in rows) r.trackId: r.rating!};
  }
}
