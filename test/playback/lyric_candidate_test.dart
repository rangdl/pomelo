import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/lyric_adapter.dart';
import 'package:pomelo/shared/models/lyric_candidate.dart';

/// 歌词候选的解析与展示逻辑。
///
/// 「选择歌词」弹窗全靠这几个判断，写错了表现是「候选列表看着对、
/// 点进去取不到词」——比直接报错难查得多。
void main() {
  group('lyricCandidateFromPlugin', () {
    test('取全字段：id / 歌名 / 歌手 / 时长 / 分数 / 标签', () {
      final candidate = lyricCandidateFromPlugin({
        'id': '34988004',
        'title': '晴天',
        'artists': ['周杰伦'],
        'duration': 269,
        'score': 60,
        'tags': ['逐字', '官方推荐'],
        'extra': {'accesskey': 'KEY'},
      }, pluginId: 'pm.kugou');

      expect(candidate, isNotNull);
      expect(candidate!.id, '34988004');
      expect(candidate.pluginId, 'pm.kugou');
      expect(candidate.title, '晴天');
      expect(candidate.artists, ['周杰伦']);
      expect(candidate.duration, const Duration(seconds: 269));
      expect(candidate.score, 60);
      expect(candidate.tags, ['逐字', '官方推荐']);
      expect(
        candidate.extra['accesskey'],
        'KEY',
        reason: '插件私域数据必须原样保留，取词时要回传',
      );
    });

    test('数字 id 转成字符串（酷狗返回的是数字）', () {
      final candidate = lyricCandidateFromPlugin({
        'id': 34988004,
      }, pluginId: 'p');
      expect(candidate?.id, '34988004');
    });

    test('缺 id 的条目丢弃', () {
      expect(lyricCandidateFromPlugin({'title': 'x'}, pluginId: 'p'), isNull);
      expect(lyricCandidateFromPlugin({'id': ''}, pluginId: 'p'), isNull);
    });

    test('非 Map 丢弃', () {
      expect(lyricCandidateFromPlugin('abc', pluginId: 'p'), isNull);
      expect(lyricCandidateFromPlugin(null, pluginId: 'p'), isNull);
    });

    test('毫秒时长自动换算成秒（插件可能给毫秒）', () {
      final candidate = lyricCandidateFromPlugin({
        'id': '1',
        'duration': 269000,
      }, pluginId: 'p');
      expect(
        candidate!.duration,
        const Duration(seconds: 269),
        reason: '269000 毫秒 = 269 秒，不能当成 269000 秒',
      );
    });

    test('artists 给单字符串也接受', () {
      final candidate = lyricCandidateFromPlugin({
        'id': '1',
        'artists': '周杰伦',
      }, pluginId: 'p');
      expect(candidate!.artists, ['周杰伦']);
    });

    test('extra 缺失时是空 map，不是 null', () {
      final candidate = lyricCandidateFromPlugin({'id': '1'}, pluginId: 'p');
      expect(candidate!.extra, isEmpty);
    });
  });

  group('时长差', () {
    const candidate = LyricCandidate(
      id: '1',
      pluginId: 'p',
      duration: Duration(seconds: 270),
    );

    test('差 1 秒不算「可能不同步」', () {
      expect(
        candidate.hasLargeDurationDiff(const Duration(seconds: 269)),
        isFalse,
      );
    });

    test('差超过 5 秒算「可能不同步」', () {
      expect(
        candidate.hasLargeDurationDiff(const Duration(seconds: 260)),
        isTrue,
      );
      expect(
        candidate.hasLargeDurationDiff(const Duration(seconds: 280)),
        isTrue,
        reason: '两个方向都要判',
      );
    });

    test('恰好 5 秒不算（阈值是「超过」）', () {
      expect(
        candidate.hasLargeDurationDiff(const Duration(seconds: 265)),
        isFalse,
      );
    });

    test('任一方时长未知时不算', () {
      expect(candidate.hasLargeDurationDiff(null), isFalse);
      const noDuration = LyricCandidate(id: '1', pluginId: 'p');
      expect(
        noDuration.hasLargeDurationDiff(const Duration(seconds: 100)),
        isFalse,
      );
      expect(candidate.hasLargeDurationDiff(Duration.zero), isFalse);
    });

    test('差不足 1 秒时返回 null（避免显示 +0s）', () {
      expect(
        candidate.durationDiff(const Duration(milliseconds: 269500)),
        isNull,
      );
    });

    test('时长差带正负号信息', () {
      final diff = candidate.durationDiff(const Duration(seconds: 260));
      expect(diff, const Duration(seconds: 10));
      final negative = candidate.durationDiff(const Duration(seconds: 280));
      expect(negative, const Duration(seconds: -10));
    });
  });

  group('展示辅助', () {
    test('缺歌名/歌手时用兜底值', () {
      const candidate = LyricCandidate(id: '1', pluginId: 'p');
      expect(candidate.titleOr('兜底歌名'), '兜底歌名');
      expect(candidate.artistsOr('兜底歌手'), '兜底歌手');
    });

    test('多歌手用顿号连接', () {
      const candidate = LyricCandidate(
        id: '1',
        pluginId: 'p',
        artists: ['周杰伦', '方文山'],
      );
      expect(candidate.artistsOr('x'), '周杰伦、方文山');
    });

    test('空字符串歌名也走兜底', () {
      const candidate = LyricCandidate(id: '1', pluginId: 'p', title: '   ');
      expect(candidate.titleOr('兜底'), '兜底');
    });
  });
}
