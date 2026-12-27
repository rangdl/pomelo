import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/matcher.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 入库流程的集成测试：真实 SQLite（内存库），覆盖
/// 「两个插件的同一首歌合并成一条 Track」这条核心链路。
void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
  });

  tearDown(() => db.close());

  Track track({
    required String pluginId,
    required String sourceKey,
    required String sourceId,
    String title = '晴天',
    List<String> artists = const ['周杰伦'],
    Duration? duration = const Duration(seconds: 269),
  }) => Track(
    title: title,
    artists: artists,
    album: '叶惠美',
    duration: duration,
    trackSources: [
      TrackSource(
        id: sourceId,
        pluginId: pluginId,
        sourceKey: sourceKey,
        raw: {'id': sourceId},
        variants: const [
          TrackVariant(qualityKey: kQuality320k, bitrate: 320, format: 'mp3'),
        ],
      ),
    ],
  );

  test('同 sourceKey 不同插件的同一章节：精确命中合并为一条', () async {
    final first = await repo.save(
      track(pluginId: 'pm.kugou-a', sourceKey: 'kg', sourceId: 'abc'),
    );
    final second = await repo.save(
      track(pluginId: 'pm.kugou-b', sourceKey: 'kg', sourceId: 'abc'),
    );

    expect(second.created, isFalse);
    expect(second.kind, MatchKind.exact);
    expect(second.track.id, first.track.id);

    final loaded = await repo.loadTrack(second.track.id!);
    // 来源 id 相同、sourceKey 相同 → identity 相同 → 不追加第二条来源。
    expect(loaded!.trackSources.length, 1);
  });

  test('不同 sourceKey 的同一首歌：规则合并，两条来源指向同一 Track', () async {
    final first = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final second = await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );

    expect(second.created, isFalse, reason: '标题+歌手+时长全中应走规则合并');
    expect(second.kind, MatchKind.rule);
    expect(second.track.id, first.track.id);

    final loaded = await repo.loadTrack(first.track.id!);
    expect(loaded!.trackSources.length, 2);
    expect(loaded.trackSources.map((s) => s.identity).toSet(), {
      'kg:abc',
      'tx:xyz',
    });
  });

  test('多来源曲目入库时全部来源都落库（聚合搜索结果场景）', () async {
    final saved = await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        album: '叶惠美',
        duration: const Duration(seconds: 269),
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            raw: {'id': 'abc'},
          ),
          TrackSource(
            id: 'xyz',
            pluginId: 'pm.qq',
            sourceKey: 'tx',
            raw: {'id': 'xyz'},
          ),
        ],
      ),
    );

    final loaded = await repo.loadTrack(saved.track.id!);
    expect(loaded!.trackSources.map((s) => s.identity).toList(), [
      'kg:abc',
      'tx:xyz',
    ]);
  });

  test('多来源曲目任一来源命中已有曲目时合并，不重复建曲', () async {
    final first = await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );
    final merged = await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        album: '叶惠美',
        duration: const Duration(seconds: 269),
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            raw: {'id': 'abc'},
          ),
          TrackSource(
            id: 'xyz',
            pluginId: 'pm.qq',
            sourceKey: 'tx',
            raw: {'id': 'xyz'},
          ),
        ],
      ),
    );

    expect(merged.created, isFalse);
    expect(merged.track.id, first.track.id);
    final loaded = await repo.loadTrack(first.track.id!);
    expect(loaded!.trackSources.map((s) => s.identity).toSet(), {
      'kg:abc',
      'tx:xyz',
    });
  });

  test('Live 版与原版不合并', () async {
    final first = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final second = await repo.save(
      track(
        pluginId: 'pm.qq',
        sourceKey: 'tx',
        sourceId: 'xyz',
        title: '晴天 (Live)',
      ),
    );

    expect(second.created, isTrue);
    expect(second.track.id, isNot(first.track.id));
  });

  test('时长缺失时仍按规则合并', () async {
    final first = await repo.save(
      track(
        pluginId: 'pm.kugou',
        sourceKey: 'kg',
        sourceId: 'abc',
        duration: null,
      ),
    );
    final second = await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );

    expect(second.kind, MatchKind.rule);
    expect(second.track.id, first.track.id);
  });

  test('收藏与播放记录分表：同一首歌收藏两次只留一条，播放记录逐次累加', () async {
    final first = await repo.addFavorite(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    await repo.addFavorite(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );
    await repo.addFavorite(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );

    final favorites = await repo.loadFavorites();
    expect(favorites.length, 1, reason: '同一首歌收藏两次只应有一条');
    expect(favorites.single.trackSources.length, 2);

    final id = first.id!;
    await repo.recordPlay(
      trackId: id,
      playedAt: DateTime(2026, 3, 7, 10),
      listened: const Duration(seconds: 40),
      validPlay: true,
    );
    await repo.recordPlay(
      trackId: id,
      playedAt: DateTime(2026, 3, 7, 11),
      listened: const Duration(seconds: 20),
    );
    final history = await repo.loadHistory();
    expect(history.length, 1, reason: '历史按曲目去重');
  });

  test('档位随来源落库并能读回', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final loaded = await repo.loadTrack(saved.track.id!);
    final variants = loaded!.primarySource!.variants;
    expect(variants.length, 1);
    expect(variants.single.qualityKey, kQuality320k);
    expect(variants.single.format, 'mp3');
  });

  test('内存索引命中：同会话内重复入库走 exact，不打分', () async {
    final first = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    expect(repo.lookupIdentity('kg:abc'), isNotNull);
    final again = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    expect(again.kind, MatchKind.exact);
    expect(again.track.id, first.track.id);
  });

  test('内存索引命中时也要落库：补全字段不能只活在返回值里', () async {
    // 首次入库：只有标题与歌手，没有封面。
    final first = await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            raw: {'id': 'abc'},
          ),
        ],
      ),
    );
    final trackId = first.track.id!;
    expect(repo.lookupIdentity('kg:abc'), trackId, reason: '应已进入内存索引');

    // 同会话内再次入库同一 identity，这次带封面、专辑与时长。
    final second = await repo.save(
      Track(
        title: '晴天',
        artists: const ['周杰伦'],
        album: '叶惠美',
        artwork: 'https://img/cover.jpg',
        duration: const Duration(seconds: 269),
        trackSources: [
          TrackSource(
            id: 'abc',
            pluginId: 'pm.kugou',
            sourceKey: 'kg',
            raw: {'id': 'abc'},
          ),
        ],
      ),
    );
    expect(second.kind, MatchKind.exact);
    expect(second.track.id, first.track.id);

    final loaded = await repo.loadTrack(trackId);
    expect(loaded!.artwork, 'https://img/cover.jpg', reason: '补全字段要落库');
    expect(loaded.album, '叶惠美');
    expect(loaded.duration, const Duration(seconds: 269));
  });

  /// identity 是计算属性，入库前与读回后必须给出同一个值。
  group('来源 identity 往返一致', () {
    Track sourceTrack({
      required String pluginId,
      required String sourceKey,
      String sourceId = 'abc',
    }) => Track(
      title: '晴天',
      artists: const ['周杰伦'],
      trackSources: [
        TrackSource(
          id: sourceId,
          pluginId: pluginId,
          sourceKey: sourceKey.isEmpty ? null : sourceKey,
          raw: {'id': sourceId},
        ),
      ],
    );

    test('带 sourceKey：无论插件 id 形态，往返都是 sourceKey:id', () async {
      for (final pluginId in ['pm.1a2b3c4d', 'lx:kw', 'mf.foo']) {
        final input = sourceTrack(pluginId: pluginId, sourceKey: 'kw');
        expect(input.identity, 'kw:abc', reason: '入库前：$pluginId');

        final saved = await repo.save(input);
        final loaded = await repo.loadTrack(saved.track.id!);

        expect(loaded!.identity, 'kw:abc', reason: '读回后：$pluginId');
      }
    });

    test('无 sourceKey：往返都是 pluginId:id', () async {
      final input = sourceTrack(pluginId: 'pm.1a2b3c4d', sourceKey: '');
      expect(input.identity, 'pm.1a2b3c4d:abc');

      final saved = await repo.save(input);
      final loaded = await repo.loadTrack(saved.track.id!);

      expect(loaded!.identity, 'pm.1a2b3c4d:abc');
    });
  });

  test('清空历史不影响曲目与收藏', () async {
    final saved = await repo.addFavorite(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    await repo.recordPlay(
      trackId: saved.id!,
      playedAt: DateTime.now(),
      listened: const Duration(seconds: 30),
    );
    await repo.clearHistory();
    expect(await repo.loadHistory(), isEmpty);
    expect((await repo.loadFavorites()).length, 1);
    expect(await repo.loadTrack(saved.id!), isNotNull);
  });

  test('历史列表按最近播放时间排序并支持分页', () async {
    for (var i = 0; i < 35; i++) {
      final saved = await repo.save(
        track(
          pluginId: 'pm.kugou',
          sourceKey: 'kg',
          sourceId: 's$i',
          title: '歌$i',
        ),
      );
      await repo.recordPlay(
        trackId: saved.track.id!,
        playedAt: DateTime(2026, 3, 1).add(Duration(minutes: i)),
        listened: const Duration(seconds: 30),
      );
    }
    final firstPage = await repo.loadHistory(limit: 30, offset: 0);
    expect(firstPage.length, 30);
    expect(firstPage.first.title, '歌34');
    final secondPage = await repo.loadHistory(limit: 30, offset: 30);
    expect(secondPage.length, 5);
    expect(secondPage.last.title, '歌0');
  });

  test('切换来源：priority 置顶，首选来源随之改变', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    await repo.save(track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'));

    final trackId = saved.track.id!;
    final before = await repo.loadTrack(trackId);
    expect(before!.primarySource!.identity, 'kg:abc');

    final changed = await repo.selectSource(trackId, 'tx:xyz');
    expect(changed, isTrue);

    final after = await repo.loadTrack(trackId);
    expect(after!.primarySource!.identity, 'tx:xyz');
    expect(after.trackSources.length, 2);
    expect(after.trackSources.last.identity, 'kg:abc');
  });

  test('切换来源：已在首位的来源返回 false，不重复写库', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    expect(await repo.selectSource(saved.track.id!, 'kg:abc'), isFalse);
  });

  test('同一来源被多条曲目引用时，入库不抛 Too many elements', () async {
    final first = await repo.save(
      track(
        pluginId: 'pm.kugou',
        sourceKey: 'kg',
        sourceId: 'dup',
        title: '虫儿飞',
      ),
    );
    final second = await repo.save(
      track(
        pluginId: 'pm.kugou',
        sourceKey: 'kg',
        sourceId: 'dup',
        title: '完全不同的歌',
        artists: const ['别的歌手'],
      ),
    );

    expect(first.track.id, isNotNull);
    expect(second.track.id, isNotNull);

    late final SaveResult third;
    await expectLater(() async {
      third = await repo.save(
        track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'dup'),
      );
    }(), completes);
    expect(third.track.id, isNotNull);
  });

  test('同一来源同一音质档位不能重复写入', () async {
    await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'v1'),
    );
    final sourceRow = await db.select(db.trackSources).getSingle();
    await expectLater(
      db
          .into(db.trackVariants)
          .insert(
            TrackVariantsCompanion.insert(
              sourceId: sourceRow.id,
              qualityKey: kQuality320k,
            ),
          ),
      throwsA(anything),
    );
  });

  test('追加本地来源：排在末尾、不改变首选来源与 identity', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final trackId = saved.track.id!;

    expect(
      await repo.attachLocalSource(
        trackId,
        pluginId: 'local',
        sourceId: '/music/晴天.flac',
      ),
      isTrue,
    );
    final loaded = await repo.loadTrack(trackId);
    expect(loaded!.primarySource!.identity, 'kg:abc');
    expect(loaded.trackSources.length, 2);
    expect(loaded.trackSources.last.pluginId, 'local');
    expect(loaded.trackSources.last.id, '/music/晴天.flac');
    expect(loaded.sourceOfPlugin('local')?.id, '/music/晴天.flac');
  });

  test('重复追加本地来源：更新路径，不重复插入', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final trackId = saved.track.id!;
    await repo.attachLocalSource(
      trackId,
      pluginId: 'local',
      sourceId: '/music/a.flac',
    );
    await repo.attachLocalSource(
      trackId,
      pluginId: 'local',
      sourceId: '/music/b.flac',
    );
    final loaded = await repo.loadTrack(trackId);
    expect(loaded!.trackSources.length, 2);
    expect(loaded.sourceOfPlugin('local')?.id, '/music/b.flac');
  });

  test('本地来源不能通过 selectSource 置顶（不改变 identity）', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final trackId = saved.track.id!;
    await repo.attachLocalSource(
      trackId,
      pluginId: 'local',
      sourceId: '/music/晴天.flac',
    );
    final loaded = await repo.loadTrack(trackId);
    final localIdentity = loaded!.sourceOfPlugin('local')!.identity;

    expect(await repo.selectSource(trackId, localIdentity), isFalse);
    final after = await repo.loadTrack(trackId);
    expect(after!.primarySource!.identity, 'kg:abc');
  });

  test('attachLocalSource 对不存在的曲目返回 false', () async {
    expect(
      await repo.attachLocalSource(
        9999,
        pluginId: 'local',
        sourceId: '/music/x.flac',
      ),
      isFalse,
    );
  });

  test('媒体库备份恢复后重建匹配键：同曲不同来源仍能规则合并', () async {
    final first = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final sections = LibraryBackupSections(db);
    await sections.importLibrary(await sections.exportLibrary());

    final second = await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
    );
    expect(second.kind, MatchKind.rule, reason: '搜索键必须随恢复重建');
    expect(second.track.id, first.track.id);
  });
}
