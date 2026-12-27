import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/features/library/domain/local_library.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 本地音乐库浏览查询：只含本地来源、搜索、排序与专辑/歌手/流派摘要。
void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
  });

  tearDown(() => db.close());

  /// 入库一首文件源曲目（本地来源）。
  Future<Track> saveLocal({
    required String title,
    List<String> artists = const ['周杰伦'],
    String? album,
    List<String> genres = const [],
    int? trackNo,
    int? discNo,
    Duration? duration,
    String? artworkUrl,
    String? path,
  }) async {
    final saved = await repo.saveItem(
      LibraryItem(
        originKind: kOriginKindFile,
        title: title,
        artists: artists,
        album: album,
        genres: genres,
        trackNo: trackNo,
        discNo: discNo,
        duration: duration,
        artworkUrl: artworkUrl,
        filePath: path ?? 'music/$title.mp3',
      ),
    );
    return saved.track;
  }

  /// 入库一首插件来源曲目（在线内容）。
  Future<Track> savePlugin({
    required String title,
    List<String> artists = const ['周杰伦'],
    String? album,
    String id = 'x',
  }) async {
    final saved = await repo.save(
      Track(
        title: title,
        artists: artists,
        album: album ?? '',
        trackSources: [
          TrackSource(id: id, pluginId: 'pm.kugou', sourceKey: 'kg'),
        ],
      ),
    );
    return saved.track;
  }

  Future<int> artistIdOf(String name) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM artists WHERE name = ? LIMIT 1',
          variables: [Variable.withString(name)],
        )
        .get();
    return rows.first.read<int>('id');
  }

  Future<int> genreIdOf(String name) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM genres WHERE name = ? LIMIT 1',
          variables: [Variable.withString(name)],
        )
        .get();
    return rows.first.read<int>('id');
  }

  group('loadLocalTracks', () {
    test('只返回带本地来源的曲目，插件在线曲目不出现', () async {
      await savePlugin(title: '在线歌曲', artists: ['在线歌手'], album: '在线专辑');
      await saveLocal(title: '本地歌曲', artists: ['本地歌手'], album: '本地专辑');

      final tracks = await repo.loadLocalTracks();
      expect(tracks.map((t) => t.title), ['本地歌曲']);
      // 本地来源还原成文件来源（可播放路径在 filePath 上）。
      final source = tracks.single.primarySource!;
      expect(source.originKind, kOriginKindFile);
      expect(source.filePath, 'music/本地歌曲.mp3');
    });

    test('既有插件来源又有本地来源的曲目只出现一次（边听边存归档）', () async {
      final online = await savePlugin(
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
      );
      await repo.attachLocalSource(
        online.id!,
        pluginId: kLocalPluginId,
        sourceId: '/archive/晴天.mp3',
      );

      final tracks = await repo.loadLocalTracks();
      expect(tracks, hasLength(1));
      expect(tracks.single.id, online.id);
      // 本地来源追加在末尾，不抢占首选来源（identity 不变）。
      expect(tracks.single.trackSources, hasLength(2));
      expect(tracks.single.primarySource!.pluginId, 'pm.kugou');
    });

    test('搜索：按标题 / 歌手 / 专辑过滤，英文不区分大小写', () async {
      await saveLocal(title: '晴天', artists: ['周杰伦'], album: '叶惠美');
      await saveLocal(title: '稻香', artists: ['周杰伦'], album: '魔杰座');
      await saveLocal(title: 'Blue Bird', artists: ['生物股长'], album: 'Blue');

      Future<List<String>> search(String q) async =>
          (await repo.loadLocalTracks(query: q)).map((t) => t.title).toList();

      expect(await search('晴天'), ['晴天']);
      expect(await search('周杰伦'), unorderedEquals(['晴天', '稻香']));
      expect(await search('叶惠美'), ['晴天']);
      expect(await search('blue'), ['Blue Bird']);
      expect(await search('  稻香  '), ['稻香']);
      // 没命中就是空。
      expect(await search('不存在的歌'), isEmpty);
    });

    test('搜索：LIKE 通配符按字面匹配', () async {
      await saveLocal(title: '100% 纯音乐', artists: ['某人']);
      await saveLocal(title: 'a_b', artists: ['某人']);
      await saveLocal(title: '普通歌曲', artists: ['某人']);

      expect((await repo.loadLocalTracks(query: '%')).map((t) => t.title), [
        '100% 纯音乐',
      ]);
      expect((await repo.loadLocalTracks(query: '_')).map((t) => t.title), [
        'a_b',
      ]);
    });

    test('排序：标题走 title_sort_key（归一化后不区分大小写）', () async {
      await saveLocal(title: 'banana', artists: ['A'], album: 'Z');
      await saveLocal(title: 'Apple', artists: ['A'], album: 'Z');
      await saveLocal(title: 'cherry', artists: ['A'], album: 'Z');

      final titles = (await repo.loadLocalTracks(sort: LocalTrackSort.title))
          .map((t) => t.title)
          .toList();
      expect(titles, ['Apple', 'banana', 'cherry']);
    });

    test('排序：歌手 / 专辑 / 加入时间', () async {
      final first = await saveLocal(
        title: '第一首',
        artists: ['B歌手'],
        album: 'B专辑',
        trackNo: 2,
      );
      final second = await saveLocal(
        title: '第二首',
        artists: ['A歌手'],
        album: 'A专辑',
        trackNo: 1,
      );
      final third = await saveLocal(
        title: '第三首',
        artists: ['A歌手'],
        album: 'A专辑',
        trackNo: 2,
      );
      // 同专辑按曲目序号排：第二首（1）在第三首（2）之前。
      expect(second.id, isNotNull);
      expect(third.id, isNotNull);
      expect(first.id, isNotNull);

      expect(
        // 同歌手按标题排序键（中文按码位比较：第三首 < 第二首）。
        (await repo.loadLocalTracks(sort: LocalTrackSort.artist))
            .map((t) => t.title),
        ['第三首', '第二首', '第一首'],
      );
      expect(
        (await repo.loadLocalTracks(sort: LocalTrackSort.album))
            .map((t) => t.title),
        ['第二首', '第三首', '第一首'],
      );
      // 加入时间：后入库的排前面。
      expect(
        (await repo.loadLocalTracks(sort: LocalTrackSort.addedAt))
            .map((t) => t.title),
        ['第三首', '第二首', '第一首'],
      );
    });

    test('按专辑 / 歌手 / 流派过滤（详情页用），且不含插件曲目', () async {
      final a = await saveLocal(
        title: '晴天',
        artists: ['周杰伦', '费玉清'],
        album: '叶惠美',
        genres: ['Pop', 'Rock'],
      );
      await saveLocal(
        title: '稻香',
        artists: ['周杰伦'],
        album: '魔杰座',
        genres: ['Pop'],
      );
      // 同专辑的插件曲目不应出现在本地专辑详情里。
      await savePlugin(title: '插件曲目', artists: ['周杰伦'], album: '叶惠美');

      final byAlbum = await repo.loadLocalTracks(
        albumId: a.albumId!,
        sort: LocalTrackSort.album,
      );
      expect(byAlbum.map((t) => t.title), ['晴天']);

      final jay = await artistIdOf('周杰伦');
      expect(
        (await repo.loadLocalTracks(artistId: jay)).map((t) => t.title),
        unorderedEquals(['晴天', '稻香']),
      );
      // 合唱歌手同样归属该歌手。
      final fei = await artistIdOf('费玉清');
      expect((await repo.loadLocalTracks(artistId: fei)).map((t) => t.title), [
        '晴天',
      ]);

      final pop = await genreIdOf('Pop');
      expect(
        (await repo.loadLocalTracks(genreId: pop)).map((t) => t.title),
        unorderedEquals(['晴天', '稻香']),
      );
      final rock = await genreIdOf('Rock');
      expect((await repo.loadLocalTracks(genreId: rock)).map((t) => t.title), [
        '晴天',
      ]);
    });

    test('分页：limit / offset，limit 为空时返回全部', () async {
      for (final title in ['A', 'B', 'C', 'D', 'E']) {
        await saveLocal(title: title, artists: ['同一歌手'], album: '同一专辑');
      }
      expect(await repo.loadLocalTracks(), hasLength(5));

      final page0 = await repo.loadLocalTracks(
        sort: LocalTrackSort.title,
        limit: 2,
      );
      final page1 = await repo.loadLocalTracks(
        sort: LocalTrackSort.title,
        limit: 2,
        offset: 2,
      );
      final page2 = await repo.loadLocalTracks(
        sort: LocalTrackSort.title,
        limit: 2,
        offset: 4,
      );
      expect(page0.map((t) => t.title), ['A', 'B']);
      expect(page1.map((t) => t.title), ['C', 'D']);
      expect(page2.map((t) => t.title), ['E']);
    });

    test('批量还原：歌手顺序 / 专辑 / 流派 / 封面 / 时长齐全', () async {
      await saveLocal(
        title: '晴天',
        artists: ['周杰伦', '费玉清'],
        album: '叶惠美',
        genres: ['Pop', 'Rock'],
        duration: const Duration(minutes: 4, seconds: 29),
        artworkUrl: 'https://img.example/ye.jpg',
      );

      final track = (await repo.loadLocalTracks()).single;
      expect(track.artists, ['周杰伦', '费玉清']);
      expect(track.artist, '周杰伦、费玉清');
      expect(track.album, '叶惠美');
      expect(track.genre, 'Pop');
      expect(track.artwork, 'https://img.example/ye.jpg');
      expect(track.duration, const Duration(minutes: 4, seconds: 29));
    });
  });

  group('本地库摘要', () {
    test('loadLocalAlbums：只统计本地曲目，封面回落到首曲封面', () async {
      final a = await saveLocal(
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
        trackNo: 1,
        artworkUrl: 'https://img.example/ye.jpg',
      );
      await saveLocal(
        title: '以父之名',
        artists: ['周杰伦'],
        album: '叶惠美',
        trackNo: 2,
      );
      await saveLocal(title: '稻香', artists: ['周杰伦'], album: '魔杰座');
      // 插件曲目单独占一张专辑，不应出现在本地专辑里。
      await savePlugin(title: '在线', artists: ['某人'], album: '在线专辑');

      final albums = await repo.loadLocalAlbums();
      expect(albums.map((a) => a.title), ['叶惠美', '魔杰座']);
      final ye = albums.firstWhere((a) => a.title == '叶惠美');
      expect(ye.id, a.albumId);
      expect(ye.trackCount, 2);
      expect(ye.artist, '周杰伦');
      expect(ye.artwork, 'https://img.example/ye.jpg');

      // 搜索：专辑名或专辑内艺人。
      expect((await repo.loadLocalAlbums(query: '魔杰')).map((a) => a.title), [
        '魔杰座',
      ]);
      expect((await repo.loadLocalAlbums(query: '周杰伦')), hasLength(2));
      expect(await repo.loadLocalAlbums(query: '在线'), isEmpty);
    });

    test('loadLocalArtists：只含主歌手，统计本地曲目数', () async {
      await saveLocal(title: '晴天', artists: ['周杰伦', '费玉清']);
      await saveLocal(title: '稻香', artists: ['周杰伦']);
      await savePlugin(title: '在线', artists: ['在线歌手']);

      final artists = await repo.loadLocalArtists();
      expect(artists.map((a) => a.name), ['周杰伦', '费玉清']);
      expect(artists.firstWhere((a) => a.name == '周杰伦').trackCount, 2);
      expect(artists.firstWhere((a) => a.name == '费玉清').trackCount, 1);

      expect((await repo.loadLocalArtists(query: '费玉')).map((a) => a.name), [
        '费玉清',
      ]);
      expect(await repo.loadLocalArtists(query: '在线歌手'), isEmpty);
    });

    test('loadLocalGenres：只统计本地曲目', () async {
      await saveLocal(title: '晴天', genres: ['Pop', 'Rock']);
      await saveLocal(title: '稻香', genres: ['Pop']);
      await savePlugin(title: '在线');

      final genres = await repo.loadLocalGenres();
      expect(genres.map((g) => g.name), ['Pop', 'Rock']);
      expect(genres.firstWhere((g) => g.name == 'Pop').trackCount, 2);
      expect(genres.firstWhere((g) => g.name == 'Rock').trackCount, 1);

      expect((await repo.loadLocalGenres(query: 'roc')).map((g) => g.name), [
        'Rock',
      ]);
    });
  });
}
