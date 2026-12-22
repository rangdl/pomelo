import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';

/// 歌单仓库单测：创建/重命名/软删除、增删曲目与重排。
void main() {
  late LibraryDatabase db;
  late PlaylistRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = PlaylistRepository(db);
  });

  tearDown(() => db.close());

  Future<void> seedTracks(int count) async {
    for (var i = 1; i <= count; i++) {
      await db
          .into(db.tracks)
          .insert(
            TracksCompanion.insert(
              id: Value(i),
              uid: 'track-$i',
              title: '曲目 $i',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
    }
  }

  test('创建歌单：返回 id，uid 唯一且非空，list 默认过滤已软删除', () async {
    final id = await repo.create(name: '通勤');
    final rows = await repo.list();
    expect(rows.single.id, id);
    expect(rows.single.name, '通勤');
    expect(rows.single.kind, 'static');
    expect(rows.single.uid, isNotEmpty);
    expect(rows.single.deleted, isFalse);
    expect(rows.single.createdAt, rows.single.updatedAt);

    // 同名歌单再创建一次也能成功，且 uid 不同。
    final secondId = await repo.create(name: '通勤');
    expect(secondId, isNot(id));
    final all = await repo.list();
    expect(all, hasLength(2));
    expect(all.map((r) => r.uid).toSet(), hasLength(2));

    await repo.softDelete(id);
    expect((await repo.list()).map((r) => r.id), [secondId]);
    final withDeleted = await repo.list(includeDeleted: true);
    expect(withDeleted.firstWhere((r) => r.id == id).deleted, isTrue);
  });

  test('rename 更新名称与 updatedAt', () async {
    final id = await repo.create(name: '旧名');
    final before = (await repo.list()).single;
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await repo.rename(id, '新名');
    final after = (await repo.list()).single;
    expect(after.name, '新名');
    expect(after.createdAt, before.createdAt);
    expect(after.updatedAt, greaterThanOrEqualTo(before.updatedAt));
  });

  test('addTrack 追加到末尾；重复添加跳过且不打乱顺序', () async {
    await seedTracks(3);
    final id = await repo.create(name: '列表');
    await repo.addTrack(id, 1);
    await repo.addTrack(id, 2);
    await repo.addTrack(id, 3);
    await repo.addTrack(id, 2);
    expect(await repo.trackIds(id), [1, 2, 3]);

    final rows =
        await (db.select(db.playlistItems)
              ..where((i) => i.playlistId.equals(id))
              ..orderBy([(i) => OrderingTerm.asc(i.position)]))
            .get();
    expect(rows.map((r) => r.position), [0, 1, 2]);
  });

  test('removeTrack 删除后 position 重排为连续 0..n-1', () async {
    await seedTracks(4);
    final id = await repo.create(name: '列表');
    for (final t in [1, 2, 3, 4]) {
      await repo.addTrack(id, t);
    }
    await repo.removeTrack(id, 2);
    expect(await repo.trackIds(id), [1, 3, 4]);
    final rows =
        await (db.select(db.playlistItems)
              ..where((i) => i.playlistId.equals(id))
              ..orderBy([(i) => OrderingTerm.asc(i.position)]))
            .get();
    expect(rows.map((r) => r.position), [0, 1, 2]);
  });

  test('reorder 调整顺序并把 position 重排为连续值', () async {
    await seedTracks(4);
    final id = await repo.create(name: '列表');
    for (final t in [1, 2, 3, 4]) {
      await repo.addTrack(id, t);
    }
    await repo.reorder(id, 0, 2);
    expect(await repo.trackIds(id), [2, 3, 1, 4]);
    await repo.reorder(id, 3, 0);
    expect(await repo.trackIds(id), [4, 2, 3, 1]);

    // 越界与原地调用不改变顺序。
    await repo.reorder(id, 99, 0);
    await repo.reorder(id, 1, 1);
    expect(await repo.trackIds(id), [4, 2, 3, 1]);

    final rows =
        await (db.select(db.playlistItems)
              ..where((i) => i.playlistId.equals(id))
              ..orderBy([(i) => OrderingTerm.asc(i.position)]))
            .get();
    expect(rows.map((r) => r.position), [0, 1, 2, 3]);
  });

  test('clear 清空曲目但保留歌单', () async {
    await seedTracks(2);
    final id = await repo.create(name: '列表');
    await repo.addTrack(id, 1);
    await repo.addTrack(id, 2);
    await repo.clear(id);
    expect(await repo.trackIds(id), isEmpty);
    expect(await repo.list(), hasLength(1));
  });
}
