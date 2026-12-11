import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/settings/lyric_display_intent.dart';

/// 歌词显示模式：用户意图与数据可用性分离。
///
/// 这是整个功能最容易被写错的一处——把它当成单个枚举存，用户在有双语的歌上
/// 选了「译+音」，切到只有翻译的歌时会失效且看不出原因。
void main() {
  group('resolve：意图 + 可用性 → 实际模式', () {
    test('没有意图时始终是原词，哪怕数据都在', () {
      const intent = LyricDisplayIntent();
      expect(
        intent.resolve(hasTranslation: true, hasRomanization: true),
        LyricDisplayMode.original,
      );
    });

    test('想要翻译且确实有翻译', () {
      const intent = LyricDisplayIntent(wantTranslation: true);
      expect(
        intent.resolve(hasTranslation: true, hasRomanization: false),
        LyricDisplayMode.translation,
      );
    });

    test('想要翻译但这首歌没有 → 退回原词，不报错', () {
      const intent = LyricDisplayIntent(wantTranslation: true);
      expect(
        intent.resolve(hasTranslation: false, hasRomanization: true),
        LyricDisplayMode.original,
        reason: '没要音译就不该显示音译',
      );
    });

    test('两者都想要且都有 → both', () {
      const intent = LyricDisplayIntent(
        wantTranslation: true,
        wantRomanization: true,
      );
      expect(
        intent.resolve(hasTranslation: true, hasRomanization: true),
        LyricDisplayMode.both,
      );
    });

    test('想要两者但只有音译 → 降级成音译', () {
      const intent = LyricDisplayIntent(
        wantTranslation: true,
        wantRomanization: true,
      );
      expect(
        intent.resolve(hasTranslation: false, hasRomanization: true),
        LyricDisplayMode.romanization,
      );
    });

    test('想要两者但都没有 → 原词', () {
      const intent = LyricDisplayIntent(
        wantTranslation: true,
        wantRomanization: true,
      );
      expect(
        intent.resolve(hasTranslation: false, hasRomanization: false),
        LyricDisplayMode.original,
      );
    });
  });

  group('next：四档轮换', () {
    test('原词 → 翻译 → 音译 → 译+音 → 原词', () {
      // 每一步都从「当前状态」推进一次，链式验证完整一圈。
      var intent = const LyricDisplayIntent();
      intent = intent.next();
      expect(intent, const LyricDisplayIntent(wantTranslation: true));
      intent = intent.next();
      expect(intent, const LyricDisplayIntent(wantRomanization: true));
      intent = intent.next();
      expect(
        intent,
        const LyricDisplayIntent(wantTranslation: true, wantRomanization: true),
      );
      intent = intent.next();
      expect(intent, const LyricDisplayIntent(), reason: '轮满一圈回到原词');
    });
  });

  group('编解码往返', () {
    test('四种组合都能往返', () {
      for (final t in [false, true]) {
        for (final r in [false, true]) {
          final intent = LyricDisplayIntent(
            wantTranslation: t,
            wantRomanization: r,
          );
          expect(
            LyricDisplayIntent.decode(intent.encode()),
            intent,
            reason: '往返后必须相等（$t/$r）',
          );
        }
      }
    });

    test('脏数据回退默认（原词），不抛异常', () {
      for (final raw in [null, '', '1', 'xyz', '11x']) {
        expect(
          LyricDisplayIntent.decode(raw),
          const LyricDisplayIntent(),
          reason: '输入 $raw',
        );
      }
    });
  });

  group('模式标签', () {
    test('每个模式都有非空中文名', () {
      for (final mode in LyricDisplayMode.values) {
        expect(mode.label, isNotEmpty);
      }
    });
  });
}
