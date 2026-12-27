import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/user_state_repository.dart';

/// 用户状态仓库单测：收藏位置、评分、播放计数与最近播放时间。
void main() {
  late LibraryDatabase db;
  late UserStateRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = UserStateRepository(db);
  });

  tearDown(() => db.close());

  Future<void> seedTrack(int id) async {
    await db
        .into(db.tracks)
        .insert(
          TracksCompanion.insert(
            id: Value(id),
            uid: 'track-$id',
            title: '曲目 $id',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
  }

  test('没有记录时 get 返回 null', () async {
    await seedTrack(1);
    expect(await repo.get(1), isNull);
  });

  test('新收藏按最大 position + 1 排到末尾；取消收藏清空 position', () async {
    await seedTrack(1);
    await seedTrack(2);
    await seedTrack(3);

    await repo.setLoved(1, true);
    await repo.setLoved(2, true);
    expect((await repo.get(1))!.favoritePosition, 0);
    expect((await repo.get(2))!.favoritePosition, 1);

    await repo.setLoved(1, false);
    final canceled = (await repo.get(1))!;
    expect(canceled.loved, isFalse);
    expect(canceled.favoritePosition, isNull);

    await repo.setLoved(3, true);
    expect(
      (await repo.get(3))!.favoritePosition,
      2,
      reason: '已取消的位置不再占用，最大值是 1',
    );
  });

  test('显式 position、重复收藏保留原位置、已收藏时未指定位置不重复排末尾', () async {
    await seedTrack(1);
    await seedTrack(2);
    await seedTrack(3);

    await repo.setLoved(1, true, position: 10);
    expect((await repo.get(1))!.favoritePosition, 10);

    await repo.setLoved(1, true);
    expect(
      (await repo.get(1))!.favoritePosition,
      10,
      reason: '重复收藏且未指定位置时保留原位置',
    );

    await repo.setLoved(2, true);
    expect((await repo.get(2))!.favoritePosition, 11);
  });

  test('取消未收藏的曲目不创建行', () async {
    await seedTrack(1);
    await repo.setLoved(1, false);
    expect(await repo.get(1), isNull);
  });

  test('setRating 写入与清除评分；维护 createdAt 与 updatedAt', () async {
    await seedTrack(1);
    await repo.setRating(1, 4);
    final created = (await repo.get(1))!;
    expect(created.rating, 4);
    expect(created.createdAt, created.updatedAt);

    await Future<void>.delayed(const Duration(milliseconds: 2));
    await repo.setRating(1, null);
    final cleared = (await repo.get(1))!;
    expect(cleared.rating, isNull);
    expect(cleared.createdAt, created.createdAt, reason: 'createdAt 不变');
    expect(cleared.updatedAt, greaterThanOrEqualTo(created.updatedAt));
  });

  test('touchPlayed 累加 playCount，lastPlayedAt 取较大值（不倒退）', () async {
    await seedTrack(1);
    await repo.touchPlayed(1, 1000);
    await repo.touchPlayed(1, 2000);
    await repo.touchPlayed(1, 1500);

    final state = (await repo.get(1))!;
    expect(state.playCount, 3);
    expect(state.lastPlayedAt, 2000);
    expect(state.loved, isFalse);
    expect(state.favoritePosition, isNull);
  });

  test('lovedTrackIds 按 favoritePosition 升序，空位置排最后', () async {
    for (var i = 1; i <= 4; i++) {
      await seedTrack(i);
    }
    await repo.setLoved(1, true, position: 5);
    await repo.setLoved(2, true, position: 1);
    await repo.setLoved(3, true);
    await repo.setLoved(4, true, position: 3);
    // 3 拿到的是 max+1 = 6；把 2 改到末尾验证排序仍按数值。
    await repo.setLoved(2, true, position: 99);

    expect(await repo.lovedTrackIds(), [4, 1, 3, 2]);
  });

  test('setRating 拒绝越界评分（1–5 或 null）', () async {
    await seedTrack(1);
    await expectLater(repo.setRating(1, 0), throwsArgumentError);
    await expectLater(repo.setRating(1, 6), throwsArgumentError);
    expect(await repo.get(1), isNull);
  });

  test('allRatings 返回全部已评分曲目，未评分与已清除的不在结果里', () async {
    await seedTrack(1);
    await seedTrack(2);
    await seedTrack(3);
    await repo.setRating(1, 5);
    await repo.setRating(2, 2);
    await repo.setRating(3, 4);
    await repo.setRating(3, null);
    expect(await repo.allRatings(), {1: 5, 2: 2});
  });
}
