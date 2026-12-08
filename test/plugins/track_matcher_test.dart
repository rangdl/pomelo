import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/track_matcher.dart';

/// 曲目匹配纯函数的单测。
///
/// 重点覆盖「合并实体」与 «挑候选» 的差别：Spotube 的阈值与打分不能直接
/// 搬过来，所以这里把每条规则单独钉死，改规则时必须先改这里。
void main() {
  MatchKeys keysOf(String title, List<String> artists) =>
      computeMatchKeys(title: title, artists: artists);

  group('归一化 computeMatchKeys', () {
    test('「晴天 - 周杰伦」去掉与歌手匹配的后缀', () {
      final keys = keysOf('晴天 - 周杰伦', ['周杰伦']);
      expect(keys.titleKey, '晴天');
      expect(keys.artistKey, '周杰伦');
      expect(keys.versionTag, '');
      expect(keys.titleFirstChar, '晴');
    });

    test('「晴天」原样保留', () {
      final keys = keysOf('晴天', ['周杰伦']);
      expect(keys.titleKey, '晴天');
    });

    test('「晴天 (Live)」剥括号并提取版本标记', () {
      final keys = keysOf('晴天 (Live)', ['周杰伦']);
      expect(keys.titleKey, '晴天');
      expect(keys.versionTag, 'live');
    });

    test('中文版本词「现场版」也识别', () {
      final keys = keysOf('晴天【现场版】', ['周杰伦']);
      expect(keys.titleKey, '晴天');
      expect(keys.versionTag, 'live');
    });

    test('标题本身带短横线、后缀不是歌手时不剥', () {
      final keys = keysOf('前奏 - 尾奏', ['周杰伦']);
      // 归一化会去掉标点，所以是「前奏尾奏」；关键是整个标题都保留，
      // 没有把「尾奏」当成歌手后缀剥掉。
      expect(keys.titleKey, '前奏尾奏');
    });

    test('全角字母小写归一', () {
      final keys = keysOf('ＱＵＥＥＮ', ['Queen']);
      expect(keys.titleKey, 'queen');
    });

    test('多歌手拼接并保留顺序', () {
      final keys = keysOf('岁月神偷', ['金玟岐', '陈粒']);
      expect(keys.artistKey, '金玟岐\u001F陈粒');
    });
  });

  group('版本否决', () {
    test('晴天 vs 晴天 (Live)：即使标题歌手时长全中也不合并', () {
      final result = matchTracks(
        newKeys: keysOf('晴天', ['周杰伦']),
        newArtists: const ['周杰伦'],
        newDuration: const Duration(seconds: 269),
        newTitle: '晴天',
        candidateKeys: keysOf('晴天 (Live)', ['周杰伦']),
        candidateArtists: const ['周杰伦'],
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天 (Live)',
      );
      expect(result.vetoed, isTrue);
      expect(result.canMerge, isFalse);
    });

    test('重制版与原版判为不同', () {
      final result = matchTracks(
        newKeys: keysOf('晴天 (Remastered 2019)', ['周杰伦']),
        newArtists: const ['周杰伦'],
        newDuration: null,
        newTitle: '晴天 (Remastered 2019)',
        candidateKeys: keysOf('晴天', ['周杰伦']),
        candidateArtists: const ['周杰伦'],
        candidateDuration: null,
        candidateTitle: '晴天',
      );
      expect(result.vetoed, isTrue);
    });
  });

  group('规则合并', () {
    test('两个插件的「晴天 - 周杰伦」合并（时长一致）', () {
      final a = keysOf('晴天 - 周杰伦', ['周杰伦']);
      final b = keysOf('晴天', ['周杰伦']);
      final result = matchTracks(
        newKeys: b,
        newArtists: const ['周杰伦'],
        newDuration: const Duration(seconds: 269),
        newTitle: '晴天',
        candidateKeys: a,
        candidateArtists: const ['周杰伦'],
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天 - 周杰伦',
      );
      expect(result.kind, MatchKind.rule);
      expect(result.canMerge, isTrue);
    });

    test('时长缺失不否决规则合并', () {
      final result = matchTracks(
        newKeys: keysOf('晴天', ['周杰伦']),
        newArtists: const ['周杰伦'],
        newDuration: null,
        newTitle: '晴天',
        candidateKeys: keysOf('晴天', ['周杰伦']),
        candidateArtists: const ['周杰伦'],
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天',
      );
      expect(result.kind, MatchKind.rule);
      expect(result.canMerge, isTrue);
    });

    test('两边时长差超过 5 秒不按规则合并', () {
      final result = matchTracks(
        newKeys: keysOf('晴天', ['周杰伦']),
        newArtists: const ['周杰伦'],
        newDuration: const Duration(seconds: 200),
        newTitle: '晴天',
        candidateKeys: keysOf('晴天', ['周杰伦']),
        candidateArtists: const ['周杰伦'],
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天',
      );
      expect(result.kind, isNot(MatchKind.rule));
    });

    test('歌手不同不按规则合并', () {
      final result = matchTracks(
        newKeys: keysOf('晴天', ['周杰伦']),
        newArtists: const ['周杰伦'],
        newDuration: null,
        newTitle: '晴天',
        candidateKeys: keysOf('晴天', ['孙燕姿']),
        candidateArtists: const ['孙燕姿'],
        candidateDuration: null,
        candidateTitle: '晴天',
      );
      expect(result.canMerge, isFalse);
    });
  });

  group('打分与阈值', () {
    test('标题+歌手+时长全中得 0.8，落在疑似区间不自动合并', () {
      final score = scoreTracks(
        newKeys: keysOf('晴天', ['周杰伦']),
        newDuration: const Duration(seconds: 269),
        newTitle: '晴天',
        candidateKeys: keysOf('晴天 (Live)', ['周杰伦']),
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天 Live',
      );
      // 标题 +0.3、歌手 +0.3、时长 +0.2
      expect(score, closeTo(0.8, 0.001));
    });

    test('相似标题不同歌名的两条被判为新建', () {
      final result = matchTracks(
        newKeys: keysOf('我的天空', ['南征北战']),
        newArtists: const ['南征北战'],
        newDuration: const Duration(seconds: 220),
        newTitle: '我的天空',
        candidateKeys: keysOf('晴天', ['周杰伦']),
        candidateArtists: const ['周杰伦'],
        candidateDuration: const Duration(seconds: 269),
        candidateTitle: '晴天',
      );
      expect(result.canMerge, isFalse);
      expect(result.score, lessThan(kSuspectedThreshold));
    });

    test('自动合并阈值是 0.9', () {
      expect(kAutoMergeThreshold, 0.9);
      expect(kSuspectedThreshold, 0.6);
    });
  });
}
