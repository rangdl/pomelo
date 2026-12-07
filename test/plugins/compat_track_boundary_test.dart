import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/lyric_adapter.dart';
import 'package:pomelo/features/plugins/compat/track_adapter.dart';
import 'package:pomelo/shared/models/track.dart';

/// 兼容层对外的两个「宿主模型进、宿主模型出」入口。
///
/// 这两个函数是消除 `Track.raw` 泄漏时新增的边界：播放层与插件运行时
/// 只传 [Track]，由兼容层内部读写 raw。用例同时锁住原字段的优先级，
/// 避免以后有人「顺手」把合并逻辑挪回调用方。
void main() {
  const origin = TrackOrigin(pluginId: 'p1', platform: 'test');

  Track trackWith(Map<String, dynamic> raw) => trackFromPlugin({
    'id': 't1',
    'title': '原歌名',
    'artist': '原歌手',
    ...raw,
  }, origin: origin);

  group('embeddedLyricOfTrack', () {
    test('曲目自带 rawLrc 时直接返回', () {
      final track = trackWith({'rawLrc': '[00:01.00] 你好'});
      expect(embeddedLyricOfTrack(track)?.content, '[00:01.00] 你好');
    });

    test('结构化 lyric 对象连同翻译一起返回', () {
      final track = trackWith({
        'lyric': {'rawLrc': '[00:01.00] hi', 'translation': '[00:01.00] 嗨'},
      });
      final doc = embeddedLyricOfTrack(track);
      expect(doc?.content, '[00:01.00] hi');
      expect(doc?.translation, '[00:01.00] 嗨');
    });

    test('没有自带歌词时返回 null（而不是空文档）', () {
      expect(embeddedLyricOfTrack(trackWith(const {})), isNull);
      expect(embeddedLyricOfTrack(trackWith({'rawLrc': '   '})), isNull);
    });
  });

  group('mergeTrackDetail', () {
    test('详情字段覆盖原条目', () {
      final track = trackWith({'id': 't1', 'title': '原歌名'});
      final merged = mergeTrackDetail(track, {
        'title': '详情歌名',
        'album': '详情专辑',
      }, origin: origin);
      expect(merged.title, '详情歌名');
      expect(merged.album, '详情专辑');
    });

    test('详情没给的字段沿用原条目', () {
      final track = trackWith({'id': 't1', 'title': '原歌名', 'artist': '原歌手'});
      final merged = mergeTrackDetail(track, {'album': '新专辑'}, origin: origin);
      expect(merged.title, '原歌名');
      expect(merged.artist, '原歌手');
      expect(merged.album, '新专辑');
    });

    test('合并后仍保留来源信息（插件归属不丢）', () {
      final track = trackWith({'id': 't1'});
      final merged = mergeTrackDetail(track, {'album': 'x'}, origin: origin);
      expect(merged.pluginId, 'p1');
    });

    test('不修改原曲目（纯函数）', () {
      final track = trackWith({'id': 't1', 'title': '原歌名'});
      mergeTrackDetail(track, {'title': '详情歌名'}, origin: origin);
      expect(track.title, '原歌名');
    });
  });
}
