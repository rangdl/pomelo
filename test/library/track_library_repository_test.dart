import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/plugins/compat/track_matcher.dart';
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
    id: sourceId,
    title: title,
    artists: artists,
    album: '叶惠美',
    duration: duration,
    trackSources: [
      TrackSource(
        id: sourceId,
        pluginId: pluginId,
        sourceKey: sourceKey,
        idSpace: SourceIdSpace.shared,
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

    final loaded = await repo.loadTrack(int.parse(second.track.id));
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

    final loaded = await repo.loadTrack(int.parse(first.track.id));
    expect(loaded!.trackSources.length, 2);
    expect(loaded.trackSources.map((s) => s.identity).toSet(), {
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

  test('收藏与历史分别记录，同一首歌只入库一次', () async {
    await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
      kind: 'favorite',
    );
    await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
      kind: 'favorite',
    );
    await repo.save(
      track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'),
      kind: 'history',
    );

    final favorites = await repo.loadLibrary('favorite');
    final history = await repo.loadLibrary('history');
    expect(favorites.length, 1, reason: '同一首歌收藏两次只应有一条');
    expect(history.length, 1);
    expect(favorites.single.trackSources.length, 2);
  });

  test('档位随来源落库并能读回', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    final loaded = await repo.loadTrack(int.parse(saved.track.id));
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

  test('清空历史不影响曲目与收藏', () async {
    await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
      kind: 'favorite',
    );
    await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
      kind: 'history',
    );
    await repo.clearLibrary('history');
    expect(await repo.loadLibrary('history'), isEmpty);
    expect((await repo.loadLibrary('favorite')).length, 1);
    expect(await repo.loadTrack(1), isNotNull);
  });

  test('切换来源：priority 置顶，首选来源随之改变', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    await repo.save(track(pluginId: 'pm.qq', sourceKey: 'tx', sourceId: 'xyz'));

    final trackId = int.parse(saved.track.id);
    final before = await repo.loadTrack(trackId);
    expect(before!.primarySource!.identity, 'kg:abc');

    final changed = await repo.selectSource(trackId, 'tx:xyz');
    expect(changed, isTrue);

    final after = await repo.loadTrack(trackId);
    expect(after!.primarySource!.identity, 'tx:xyz');
    // 两条来源都还在，只是顺序变了。
    expect(after.trackSources.length, 2);
    expect(after.trackSources.last.identity, 'kg:abc');
  });

  test('切换来源：已在首位的来源返回 false，不重复写库', () async {
    final saved = await repo.save(
      track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'abc'),
    );
    expect(
      await repo.selectSource(int.parse(saved.track.id), 'kg:abc'),
      isFalse,
    );
  });

  test('同一来源被多条曲目引用时，入库不抛 Too many elements', () async {
    // 构造两条不同曲目、但来源标识完全相同的记录（历史数据里真实出现过：
    // 共享 sourceKey 下多个插件声明同一 sourceId）。
    // 以前 _findBySource 用 getSingleOrNull，命中多条会抛
    // `Bad state: Too many elements`，整次入库（含记播放历史）失败。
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

    // 两次都成功入库（未抛异常）。
    expect(first.track.id, isNotEmpty);
    expect(second.track.id, isNotEmpty);

    // 再存一次同来源，仍然不崩。
    late final SaveResult third;
    await expectLater(() async {
      third = await repo.save(
        track(pluginId: 'pm.kugou', sourceKey: 'kg', sourceId: 'dup'),
      );
    }(), completes);
    expect(third.track.id, isNotEmpty);
  });
}
