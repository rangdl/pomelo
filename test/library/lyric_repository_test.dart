import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/lyric_repository.dart';

/// 歌词仓库单测：唯一键 upsert、生效版本切换、删除。
void main() {
  late LibraryDatabase db;
  late LyricRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = LyricRepository(db);
  });

  tearDown(() => db.close());

  Future<int> seedTrack(int id) async {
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
    return id;
  }

  test('保存歌词：写入 SHA-256 contentHash 并默认生效', () async {
    final trackId = await seedTrack(1);
    const content = '[00:00.00]晴天';
    final id = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: content,
      source: 'plugin:pm.demo',
      offsetMs: 120,
      confidence: 0.8,
    );

    final row = (await repo.listLyrics(trackId)).single;
    expect(row.id, id);
    expect(row.contentHash, sha256.convert(utf8.encode(content)).toString());
    expect(row.offsetMs, 120);
    expect(row.confidence, closeTo(0.8, 1e-9));
    expect(row.isActive, isTrue);
    expect((await repo.activeLyric(trackId))?.id, id);
  });

  test('相同唯一键再次保存：保持原 id、更新元信息，不新增行', () async {
    final trackId = await seedTrack(1);
    final first = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '同一份歌词',
      source: 'manual',
    );
    final second = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '同一份歌词',
      source: 'manual',
      offsetMs: 500,
      confidence: 0.5,
    );

    expect(second, first);
    final rows = await repo.listLyrics(trackId);
    expect(rows, hasLength(1));
    expect(rows.single.offsetMs, 500);
    expect(rows.single.confidence, closeTo(0.5, 1e-9));
  });

  test('新版本默认生效：同曲其它版本 isActive 被置 false', () async {
    final trackId = await seedTrack(1);
    final first = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '版本一',
      source: 'a',
    );
    final second = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '版本二',
      source: 'b',
    );

    final rows = await repo.listLyrics(trackId);
    expect(rows.firstWhere((r) => r.id == first).isActive, isFalse);
    expect(rows.firstWhere((r) => r.id == second).isActive, isTrue);
    expect((await repo.activeLyric(trackId))?.id, second);
  });

  test('activate=false 不抢生效版本', () async {
    final trackId = await seedTrack(1);
    final first = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '版本一',
      source: 'a',
    );
    final second = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '版本二',
      source: 'b',
      activate: false,
    );

    expect((await repo.activeLyric(trackId))?.id, first);
    final rows = await repo.listLyrics(trackId);
    expect(rows.firstWhere((r) => r.id == second).isActive, isFalse);
  });

  test('setActive 切换生效版本；跨曲目或不存在时抛 StateError 且不改状态', () async {
    final t1 = await seedTrack(1);
    final t2 = await seedTrack(2);
    final a = await repo.saveLyric(
      t1,
      format: 'lrc',
      content: '一',
      source: 'a',
    );
    final b = await repo.saveLyric(
      t1,
      format: 'lrc',
      content: '二',
      source: 'b',
    );
    final other = await repo.saveLyric(
      t2,
      format: 'lrc',
      content: '别曲',
      source: 'c',
    );

    await repo.setActive(t1, a);
    expect((await repo.activeLyric(t1))?.id, a);
    expect((await repo.listLyrics(t1)).where((r) => r.isActive), hasLength(1));

    await expectLater(repo.setActive(t1, other), throwsStateError);
    await expectLater(repo.setActive(t1, 99999), throwsStateError);
    expect((await repo.activeLyric(t1))?.id, a, reason: '失败不应清掉原生效版本');
    expect((await repo.activeLyric(t2))?.id, other);
    expect(b, isNot(a));
  });

  test('listLyrics 按 id 升序；deleteLyric 删除指定版本', () async {
    final trackId = await seedTrack(1);
    final a = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '一',
      source: 'a',
    );
    final b = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '二',
      source: 'b',
    );
    expect((await repo.listLyrics(trackId)).map((r) => r.id), [a, b]);

    await repo.deleteLyric(a);
    expect((await repo.listLyrics(trackId)).map((r) => r.id), [b]);
    expect((await repo.activeLyric(trackId))?.id, b);
  });

  test('按曲偏移：写入当前生效歌词行的 offset_ms、读取与更新互不重复建行', () async {
    final trackId = await seedTrack(1);
    final id = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]晴天',
      source: 'manual',
    );
    expect(await repo.activeOffsetMs(trackId), 0);

    await repo.setActiveOffsetMs(trackId, 320);
    expect(await repo.activeOffsetMs(trackId), 320);
    expect((await repo.activeLyric(trackId))?.offsetMs, 320);
    expect(await repo.listLyrics(trackId), hasLength(1));

    await repo.setActiveOffsetMs(trackId, -150);
    expect(await repo.activeOffsetMs(trackId), -150);
    expect((await repo.activeLyric(trackId))?.id, id);
    expect(await repo.listLyrics(trackId), hasLength(1));
  });

  test('无歌词行时保存按曲偏移：插入占位行，真实歌词保存后沿用偏移', () async {
    final trackId = await seedTrack(1);
    await repo.setActiveOffsetMs(trackId, 450);

    final placeholder = (await repo.activeLyric(trackId))!;
    expect(placeholder.source, LyricRepository.offsetPlaceholderSource);
    expect(placeholder.content, isEmpty);
    expect(placeholder.offsetMs, 450);
    expect(await repo.activeOffsetMs(trackId), 450);

    final id = await repo.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]七里香',
      source: 'manual',
    );
    final active = (await repo.activeLyric(trackId))!;
    expect(active.id, id);
    expect(active.offsetMs, 450, reason: '真实歌词生效时应沿用占位行的按曲偏移');
    expect(await repo.activeOffsetMs(trackId), 450);
    expect(await repo.listLyrics(trackId), hasLength(2));
    expect((await repo.listLyrics(trackId)).first.id, placeholder.id);
  });

  test('按曲偏移互不影响：不同曲目各自保存', () async {
    final t1 = await seedTrack(1);
    final t2 = await seedTrack(2);
    await repo.setActiveOffsetMs(t1, 100);
    await repo.setActiveOffsetMs(t2, -200);
    expect(await repo.activeOffsetMs(t1), 100);
    expect(await repo.activeOffsetMs(t2), -200);
    expect(await repo.activeOffsetMs(999), 0);
  });
}
