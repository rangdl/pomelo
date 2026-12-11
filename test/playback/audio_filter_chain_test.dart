import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/models/equalizer.dart';

/// 滤镜链合成：均衡器与响度归一共用 mpv 的 `af` 属性。
///
/// 这组测试锁的是「两者不能互相覆盖」——`af` 是单个字符串，谁后写谁生效。
/// 如果各自 `setProperty('af', ...)`，用户开着均衡器打开响度归一，
/// 均衡器就会被静默冲掉。
void main() {
  group('均衡器', () {
    test('全平坦时不产生滤镜', () {
      expect(buildAudioFilter(kEqualizerFlatGains), '');
    });

    test('单个频段生成一个 equalizer 滤镜', () {
      final gains = List<double>.filled(kEqualizerBandCount, 0);
      gains[0] = 6;
      final af = buildAudioFilter(gains);
      expect(af, startsWith('lavfi=['));
      expect(af, contains('equalizer=f=31:t=q:w=1:g=6.0'));
      // 其余频段是 0，不该出现。
      expect('equalizer'.allMatches(af).length, 1);
    });

    test('多个频段按频率顺序拼接', () {
      final gains = List<double>.filled(kEqualizerBandCount, 0);
      gains[0] = 3;
      gains[1] = -4;
      final af = buildAudioFilter(gains);
      expect(
        af,
        'lavfi=[equalizer=f=31:t=q:w=1:g=3.0,'
        'equalizer=f=62:t=q:w=1:g=-4.0]',
      );
    });
  });

  group('响度归一', () {
    test('单独开启时只有 dynaudnorm', () {
      final af = buildAudioFilter(kEqualizerFlatGains, normalizeLoudness: true);
      expect(af, 'lavfi=[dynaudnorm=f=500:g=15:p=0.9:m=10:s=0]');
    });

    test('与均衡器共存时两条滤镜都在，均衡器在前', () {
      final gains = List<double>.filled(kEqualizerBandCount, 0);
      gains[0] = 5;
      final af = buildAudioFilter(gains, normalizeLoudness: true);
      final eqIndex = af.indexOf('equalizer=');
      final normIndex = af.indexOf('dynaudnorm=');
      expect(eqIndex, greaterThanOrEqualTo(0), reason: '均衡器不能被响度归一冲掉');
      expect(normIndex, greaterThanOrEqualTo(0), reason: '响度归一不能被均衡器冲掉');
      expect(
        eqIndex,
        lessThan(normIndex),
        reason: '均衡器应在响度归一之前：dynaudnorm 要补偿均衡后的电平',
      );
    });

    test('均衡器全平坦时响度归一仍然生效', () {
      // 这是最容易出错的组合：用户没调均衡器、只开了响度归一。
      final af = buildAudioFilter(kEqualizerFlatGains, normalizeLoudness: true);
      expect(af, isNotEmpty);
      expect(af, contains('dynaudnorm'));
      expect(af, isNot(contains('equalizer')));
    });

    test('两者都关时清空滤镜链', () {
      expect(
        buildAudioFilter(kEqualizerFlatGains, normalizeLoudness: false),
        '',
      );
    });
  });

  group('lavfi 桥接', () {
    test('所有滤镜都在 lavfi=[...] 里', () {
      // equalizer 与 dynaudnorm 都是 ffmpeg 滤镜，不是 mpv 原生滤镜。
      // 不走 lavfi 桥接会报 Filter not found。
      final gains = List<double>.filled(kEqualizerBandCount, 0);
      gains[0] = 2;
      expect(
        buildAudioFilter(gains, normalizeLoudness: true),
        startsWith('lavfi=['),
      );
      expect(buildAudioFilter(gains, normalizeLoudness: true), endsWith(']'));
    });

    test('增益用一位小数，不产生科学计数法', () {
      final gains = List<double>.filled(kEqualizerBandCount, 0);
      gains[0] = 0.0000001;
      // 这种量级低于静默阈值，直接被跳过——但更关键的是不能输出 1e-7。
      expect(buildAudioFilter(gains), '');
      gains[0] = 1.23456;
      expect(buildAudioFilter(gains), contains('g=1.2'));
    });
  });
}
