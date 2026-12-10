import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/quality_downgrade.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 音质逐档降级的判定规则。
///
/// 核心事实：上游在请求音质不可用时**常静默返回更低音质**，
/// 「拿到链接」不等于「拿到请求的音质」。
void main() {
  group('降级链', () {
    test('请求无损：flac24bit → flac → 320k → 128k', () {
      expect(QualityDowngradePlan(kQualityFlac24bit).tiers, [
        kQualityFlac24bit,
        kQualityFlac,
        kQuality320k,
        kQuality128k,
      ]);
    });

    test('请求 320k 时不会升到 flac', () {
      final plan = QualityDowngradePlan(kQuality320k);
      expect(plan.tiers, [kQuality320k, kQuality128k]);
      expect(plan.tiers, isNot(contains(kQualityFlac)));
    });

    test('请求 128k 只有一档', () {
      expect(QualityDowngradePlan(kQuality128k).tiers, [kQuality128k]);
    });
  });

  group('档位写法换算', () {
    test('PM 用统一档位名', () {
      final plan = QualityDowngradePlan(kQualityFlac);
      expect(plan.valueFor(kQualityFlac, isPm: true), 'flac');
      expect(plan.valueFor(kQuality320k, isPm: true), '320k');
    });

    test('MusicFree / LX 用 low/standard/high/super', () {
      final plan = QualityDowngradePlan(kQualityFlac);
      expect(plan.valueFor(kQualityFlac24bit, isPm: false), 'super');
      expect(plan.valueFor(kQualityFlac, isPm: false), 'high');
      expect(plan.valueFor(kQuality320k, isPm: false), 'standard');
      expect(plan.valueFor(kQuality128k, isPm: false), 'low');
    });
  });

  group('实际音质判定', () {
    test('插件没声明实际音质时接受（无从校验）', () {
      final plan = QualityDowngradePlan(kQualityFlac);
      expect(plan.verdict(null, 0), QualityVerdict.accept);
      expect(plan.verdict('', 0), QualityVerdict.accept);
      expect(plan.verdict('???', 0), QualityVerdict.accept);
    });

    test('正好拿到请求的档位：接受', () {
      final plan = QualityDowngradePlan(kQualityFlac);
      expect(plan.verdict('flac', 0), QualityVerdict.accept);
    });

    test('拿到更高的档位：接受（不惩罚）', () {
      final plan = QualityDowngradePlan(kQuality320k);
      // 请求 320k（链里是 [320k, 128k]），实际给了 flac：
      // flac 不在链里 → 无从比较 → 接受。
      expect(plan.verdict('flac', 0), QualityVerdict.accept);
    });

    test('请求无损却拿到 320k：继续降档', () {
      final plan = QualityDowngradePlan(kQualityFlac24bit);
      expect(plan.verdict('320k', 0), QualityVerdict.keepDowngrading);
    });

    test('插件用 MusicFree 写法回填（super/high）也能识别', () {
      final plan = QualityDowngradePlan(kQualityFlac24bit);
      expect(plan.verdict('super', 0), QualityVerdict.accept);
      expect(plan.verdict('high', 0), QualityVerdict.keepDowngrading);
      expect(plan.verdict('standard', 0), QualityVerdict.keepDowngrading);
    });

    test('已经在最低档时不再继续降', () {
      final plan = QualityDowngradePlan(kQualityFlac24bit);
      expect(plan.hasNext(3), isFalse);
      expect(plan.next(3), isNull);
    });

    test('降到最后拿到的低档仍可用（有总比没有好）', () {
      final plan = QualityDowngradePlan(kQualityFlac24bit);
      // 在最后一档（128k）上，实际也是 128k：达标。
      expect(plan.verdict('128k', 3), QualityVerdict.accept);
    });

    test('跳到中间档时，比该档更低的才继续降', () {
      final plan = QualityDowngradePlan(kQualityFlac24bit);
      // 第 1 档是 flac：拿到 320k → 继续；拿到 flac → 接受。
      expect(plan.verdict('320k', 1), QualityVerdict.keepDowngrading);
      expect(plan.verdict('flac', 1), QualityVerdict.accept);
      // 拿到 flac24bit（比当前档高）：接受。
      expect(plan.verdict('flac24bit', 1), QualityVerdict.accept);
    });
  });
}
