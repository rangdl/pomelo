import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/media_adapter.dart';
import 'package:pomelo/features/plugins/compat/track_adapter.dart';
import 'package:pomelo/shared/models/media_item.dart';

void main() {
  group('MusicFree 样例归一', () {
    const origin = TrackOrigin(pluginId: 'mf', platform: '酷狗');

    test('字段归一', () {
      final track = trackFromPlugin(const {
        'id': 'k1',
        'title': '<em>晴天</em>',
        'artist': '周杰伦',
        'album': '叶惠美',
        'artwork': 'https://img/cover.jpg',
        'duration': 269,
        'platform': '酷狗',
      }, origin: origin);

      expect(track.id, isNull);
      expect(track.primarySource!.id, 'k1');
      // 搜索高亮标签在兼容层清掉。
      expect(track.title, '晴天');
      expect(track.artists, const ['周杰伦']);
      expect(track.artist, '周杰伦');
      expect(track.album, '叶惠美');
      expect(track.artwork, 'https://img/cover.jpg');
      expect(track.duration, const Duration(seconds: 269));
      expect(track.pluginId, 'mf');
      expect(track.identity, 'mf:k1');
      // platform 只存在于不透明原始数据里。
      expect(track.raw['platform'], '酷狗');
    });
  });

  group('PM 样例归一', () {
    test('多歌手与字符串时长', () {
      const origin = TrackOrigin(
        pluginId: 'pm',
        platform: 'tx',
        primarySourceKey: 'tx',
        isPm: true,
      );
      final track = trackFromPlugin(const {
        'id': 's1',
        'title': '夜曲',
        'artists': [
          {'name': '周杰伦'},
          {'name': '费玉清'},
        ],
        'albumName': '十一月的萧邦',
        'cover': 'https://img/pm.jpg',
        'interval': '04:32',
        'source': 'tx',
      }, origin: origin);

      expect(track.title, '夜曲');
      expect(track.artists, const ['周杰伦', '费玉清']);
      expect(track.artist, '周杰伦、费玉清');
      expect(track.album, '十一月的萧邦');
      expect(track.duration, const Duration(seconds: 272));
      expect(track.sourceKey, 'tx');
      // shared 源的 identity 不带插件前缀，可跨 PM 插件合并。
      expect(track.identity, 'tx:s1');
    });

    test('PM 源不区分 shared/private：identity 一律 sourceKey:id', () {
      const origin = TrackOrigin(
        pluginId: 'pm',
        platform: 'tx',
        primarySourceKey: 'tx',
        isPm: true,
      );
      final track = trackFromPlugin(const {
        'id': 's2',
        'title': '七里香',
        'source': 'tx',
      }, origin: origin);

      // sourceKey 非空即共享，与插件格式无关。
      expect(track.identity, 'tx:s2');
    });
  });

  group('LX 样例归一', () {
    test('singer / interval / img 等字段', () {
      const origin = TrackOrigin(pluginId: 'lx', platform: 'lx');
      final track = trackFromPlugin(const {
        'songmid': 'lx1',
        'name': '海阔天空',
        'singer': 'Beyond',
        'albumName': '乐与怒',
        'interval': 326,
        'img': 'https://img/lx.jpg',
      }, origin: origin);

      expect(track.id, isNull);
      expect(track.primarySource!.id, 'lx1');
      expect(track.title, '海阔天空');
      expect(track.artists, const ['Beyond']);
      expect(track.album, '乐与怒');
      expect(track.duration, const Duration(seconds: 326));
      expect(track.artwork, 'https://img/lx.jpg');
      expect(track.identity, 'lx:lx1');
    });
  });

  group('往返无损', () {
    test('落盘 JSON 往返保留宿主字段与 raw', () {
      const origin = TrackOrigin(pluginId: 'mf', platform: '网易');
      final track = trackFromPlugin(const {
        'id': 'r1',
        'title': '稻香',
        'artist': '周杰伦',
        'platform': '网易',
        'qualities': {
          'standard': {'url': 'https://audio/r1.mp3'},
        },
      }, origin: origin);

      final back = trackFromJson(trackToJson(track));
      expect(back.id, track.id);
      expect(back.title, track.title);
      expect(back.artists, track.artists);
      expect(back.identity, track.identity);
      expect(back.raw, track.raw);
    });

    test('下发给插件时剥离宿主内部标记，保留插件字段', () {
      const origin = TrackOrigin(pluginId: 'mf', platform: '网易');
      final track = trackFromPlugin(const {
        'id': 'r2',
        'title': '告白气球',
        'platform': '网易',
        'source': 'wy',
      }, origin: origin);

      final payload = trackPayload(track);
      expect(payload['platform'], '网易');
      expect(payload['source'], 'wy');
      expect(payload.containsKey('_pluginId'), isFalse);
      expect(payload.containsKey('_sourceKey'), isFalse);
      expect(payload.containsKey('_identity'), isFalse);
      expect(payload.containsKey('lxSource'), isFalse);
    });

    test('集合条目往返同样剥离内部标记', () {
      const origin = TrackOrigin(pluginId: 'pm', platform: 'tx');
      final item = mediaItemFromPlugin(
        const {
          'id': 'sheet1',
          'name': '华语热歌',
          'coverImgUrl': 'https://img/sheet.jpg',
          'description': '精选',
          'platform': 'tx',
        },
        kind: MediaKind.sheet,
        origin: origin,
      );

      expect(item, isA<SheetItem>());
      expect(item.title, '华语热歌');
      expect(item.description, '精选');
      expect(item.pluginId, 'pm');

      final payload = mediaItemToPlugin(item);
      expect(payload['platform'], 'tx');
      expect(payload.containsKey('_pluginId'), isFalse);
      expect(payload.containsKey('_sourceKey'), isFalse);
      expect(payload.containsKey('_identity'), isFalse);
    });
  });
}
