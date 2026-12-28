import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/features/plugins/compat/library_adapter.dart';
import 'package:pomelo/features/plugins/compat/track_adapter.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 兼容层媒体库适配的单测：
/// - `libraryItemFromPlugin` 归一字段与原样透传的 pluginPayload；
/// - `libraryItemFromTrack` 不重编码插件 raw；
/// - `LibraryItem.toTrack` 生成入库用 Track（文件源 / 插件两种来源）；
/// - `libraryRootsFromPlugin` / `libraryPlaylistsFromPlugin` 脏数据过滤；
/// - `rawToStorage` / `rawFromStorage` 损坏降级。
void main() {
  const origin = TrackOrigin(pluginId: 'pm.navidrome', platform: 'navidrome');

  group('libraryItemFromPlugin', () {
    test('归一展示字段，多流派拆分，年份取自 releaseDate', () {
      final item = libraryItemFromPlugin({
        'id': 't1',
        'title': '<em>晴天</em>',
        'artists': ['周杰伦'],
        'album': '叶惠美',
        'albumArtist': '周杰伦',
        'genre': '流行 / 华语',
        'releaseDate': '2003-07-31',
        'trackNo': '3',
        'discNo': 1,
        'duration': 269000,
        'composer': '周杰伦',
        'lyricist': '周杰伦',
        'artwork': 'http://img/cover.jpg',
        'albumId': 'al-1',
      }, origin: origin);

      expect(item.originKind, 'plugin');
      expect(item.title, '晴天');
      expect(item.artists, ['周杰伦']);
      expect(item.album, '叶惠美');
      expect(item.albumArtist, '周杰伦');
      expect(item.genres, ['流行', '华语']);
      expect(item.year, 2003);
      expect(item.trackNo, 3);
      expect(item.discNo, 1);
      expect(item.duration, const Duration(milliseconds: 269000));
      expect(item.composer, '周杰伦');
      expect(item.lyricist, '周杰伦');
      expect(item.artworkUrl, 'http://img/cover.jpg');
      expect(item.pluginId, 'pm.navidrome');
      expect(item.externalId, 't1');
      expect(item.albumIdHint, 'al-1');
      expect(item.versionTag, '');
      expect(item.sourceKey, isNull);
    });

    test('pluginPayload 原样透传插件条目并带 platform 契约字段', () {
      final item = libraryItemFromPlugin({
        'id': 'x',
        'title': '歌',
        'platform': 'kw',
        '_custom': 1,
      }, origin: origin);
      final payload = jsonDecode(item.pluginPayload!) as Map;
      expect(payload['id'], 'x');
      // 契约字段 platform 以宿主声明的 origin 为准（覆盖条目里的脏值）。
      expect(payload['platform'], 'navidrome');
      expect(payload['_custom'], 1);
    });

    test('Genres 列表与版本标记识别', () {
      final item = libraryItemFromPlugin({
        'id': '2',
        'name': '晴天 (Live)',
        'genres': ['流行', '', '摇滚'],
      }, origin: origin);
      expect(item.genres, ['流行', '摇滚']);
      expect(item.versionTag, 'live');
      expect(item.trackNo, isNull);
      expect(item.duration, isNull);
      expect(item.pluginPayload, contains('"platform":"navidrome"'));
    });

    test('sourceKey 显式传入优先于条目声明', () {
      final item = libraryItemFromPlugin(
        {'id': '3', 'title': 't', 'source': 'kg'},
        origin: origin,
        sourceKey: 'override',
      );
      expect(item.sourceKey, 'override');
    });
  });

  group('libraryItemFromTrack', () {
    test('从宿主 Track 适配，raw 编码进 pluginPayload', () {
      final track = trackFromPlugin({
        'id': 'abc',
        'name': '七里香',
        'artists': ['周杰伦'],
        'album': '七里香',
        'genre': '流行',
        'releaseDate': '2004',
        'trackNo': 1,
        'duration': 299000,
        'cover': 'http://img/7.jpg',
      }, origin: origin);

      final item = libraryItemFromTrack(track, pluginId: 'pm.navidrome');
      expect(item.title, '七里香');
      expect(item.artists, ['周杰伦']);
      expect(item.album, '七里香');
      expect(item.genres, ['流行']);
      expect(item.year, 2004);
      // `trackFromPlugin` 不解析 trackNo，来自 Track 适配时保持 null。
      expect(item.trackNo, isNull);
      expect(item.duration, const Duration(milliseconds: 299000));
      expect(item.artworkUrl, 'http://img/7.jpg');
      expect(item.pluginId, 'pm.navidrome');
      expect(item.externalId, 'abc');
      final payload = jsonDecode(item.pluginPayload!) as Map;
      expect(payload['platform'], 'navidrome');
      expect(payload['id'], 'abc');
    });

    test('genre 为空时 genres 为空列表，raw 仍带 platform', () {
      final track = Track(
        title: '无流派',
        trackSources: [const TrackSource(id: 'i1', pluginId: 'pm.p', raw: {})],
      );
      final item = libraryItemFromTrack(track, pluginId: 'pm.p');
      expect(item.genres, isEmpty);
      expect(item.pluginId, 'pm.p');
      expect(item.externalId, 'i1');
      expect(jsonDecode(item.pluginPayload!), {'platform': ''});
    });
  });

  group('LibraryItem.toTrack / identity', () {
    test('插件来源：生成单来源 Track，originKey 与 identity 一致', () {
      final item = LibraryItem(
        originKind: 'plugin',
        title: '歌',
        artists: const ['a'],
        pluginId: 'pm.kugou',
        sourceKey: 'kg',
        externalId: '42',
        pluginPayload: '{}',
      );
      final track = item.toTrack();
      expect(track.trackSources, hasLength(1));
      final source = track.trackSources.single;
      expect(source.pluginId, 'pm.kugou');
      expect(source.sourceKey, 'kg');
      expect(source.id, '42');
      expect(source.originKind, kOriginKindPlugin);
      expect(source.originKey, 'kg:42');
      expect(source.identity, item.identity);
      expect(item.identity, 'kg:42');
      expect(track.genre, '');
    });

    test('插件来源无 sourceKey：pluginId:id', () {
      final item = LibraryItem(
        originKind: 'plugin',
        title: '歌',
        pluginId: 'mf.foo',
        externalId: 'abc',
      );
      expect(item.identity, 'mf.foo:abc');
      expect(item.toTrack().trackSources.single.originKey, 'mf.foo:abc');
    });

    test(
      '文件来源：originKey 为 file:<fileSourceId>:<path>，CUE 分轨 identity 追加 #startMs',
      () {
        final item = LibraryItem(
          originKind: kOriginKindFile,
          title: '分轨',
          fileSourceId: 7,
          filePath: 'album/track.flac',
          startMs: 269000,
          endMs: 500000,
          cuePath: 'album/album.cue',
        );
        final track = item.toTrack();
        final source = track.trackSources.single;
        expect(source.originKind, kOriginKindFile);
        expect(source.pluginId, isNull);
        expect(source.sourceKey, isNull);
        expect(source.fileSourceId, 7);
        expect(source.filePath, 'album/track.flac');
        expect(source.originKey, 'file:7:album/track.flac');
        expect(source.startMs, 269000);
        expect(source.endMs, 500000);
        expect(source.cuePath, 'album/album.cue');
        expect(source.identity, 'file:7:album/track.flac#269000');
        expect(item.identity, source.identity);
      },
    );

    test('文件来源非 CUE：identity 为 file:<fileSourceId>:<path>', () {
      final item = LibraryItem(
        originKind: kOriginKindFile,
        title: '整轨',
        fileSourceId: 7,
        filePath: 'song.flac',
      );
      expect(item.identity, 'file:7:song.flac');
      expect(item.toTrack().trackSources.single.identity, 'file:7:song.flac');
    });
  });

  group('libraryRootsFromPlugin / libraryPlaylistsFromPlugin', () {
    test('过滤空条目，id/name 互补', () {
      final roots = libraryRootsFromPlugin([
        {'id': 'r1', 'name': '音乐库'},
        {'key': 'r2', 'title': '<b>专辑</b>', 'type': 'music'},
        {'name': '只有名字'},
        {},
      ]);
      expect(roots, hasLength(3));
      expect(roots[0].id, 'r1');
      expect(roots[1].name, '专辑');
      expect(roots[1].type, 'music');
      expect(roots[2].id, '只有名字');
    });

    test('歌单摘要归一 comment 与 trackCount', () {
      final lists = libraryPlaylistsFromPlugin([
        {'uuid': 'p1', 'name': '歌单', 'description': '简介', 'track_count': '12'},
        {'id': 'p2', 'title': '空'},
        {},
      ]);
      expect(lists, hasLength(2));
      expect(lists[0].id, 'p1');
      expect(lists[0].comment, '简介');
      expect(lists[0].trackCount, 12);
      expect(lists[1].comment, isNull);
      expect(lists[1].trackCount, isNull);
    });
  });

  group('rawToStorage / rawFromStorage', () {
    test('往返保持内容', () {
      const source = TrackSource(
        id: '1',
        raw: {
          'id': '1',
          'platform': 'kw',
          'nested': {'a': 1},
        },
      );
      final text = rawToStorage(source);
      expect(rawFromStorage(text), {
        'id': '1',
        'platform': 'kw',
        'nested': {'a': 1},
      });
    });

    test('空串与损坏 JSON 降级为空 Map', () {
      expect(rawFromStorage(''), isEmpty);
      expect(rawFromStorage('{bad'), isEmpty);
      expect(rawFromStorage('[1,2]'), isEmpty);
      expect(rawFromStorage('null'), isEmpty);
    });
  });
}
