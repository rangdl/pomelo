import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/equalizer.dart';

void main() {
  group('buildAudioFilter', () {
    test('全平坦返回空串（清除滤镜链）', () {
      expect(buildAudioFilter(kEqualizerFlatGains), '');
      expect(buildAudioFilter(List<double>.filled(10, 0)), '');
    });

    test('必须走 lavfi 桥接而不是裸 equalizer', () {
      // equalizer 是 ffmpeg 滤镜，裸写 af=equalizer=... 会被 mpv 拒绝。
      final af = buildAudioFilter([6, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
      expect(af, startsWith('lavfi=['));
      expect(af, endsWith(']'));
      expect(af, isNot(startsWith('equalizer=')));
    });

    test('单段：频率、Q、增益格式正确', () {
      final af = buildAudioFilter([6, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
      expect(af, 'lavfi=[equalizer=f=31:t=q:w=1:g=6.0]');
    });

    test('多段按频率顺序串接', () {
      final af = buildAudioFilter([0, 0, 3, 0, 0, 0, -2.5, 0, 0, 0]);
      expect(
        af,
        'lavfi=[equalizer=f=125:t=q:w=1:g=3.0,'
        'equalizer=f=2000:t=q:w=1:g=-2.5]',
      );
    });

    test('增益超出 ±15 被钳制', () {
      final af = buildAudioFilter([99, 0, 0, 0, 0, 0, 0, 0, 0, -99]);
      expect(af, contains('f=31:t=q:w=1:g=15.0'));
      expect(af, contains('f=16000:t=q:w=1:g=-15.0'));
    });

    test('不使用科学计数法（mpv 滤镜解析器不认）', () {
      final af = buildAudioFilter([0.0001, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
      // 0.0001 低于静音阈值，应被整体当作平坦。
      expect(af, '');
      final af2 = buildAudioFilter([0.06, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
      expect(af2, isNot(contains('e-')));
      expect(af2, contains('g=0.1'));
    });

    test('增益 0 的段被跳过，减少 DSP 开销', () {
      final af = buildAudioFilter([0, 0, 0, 0, 0, 3, 0, 0, 0, 0]);
      expect(af, 'lavfi=[equalizer=f=1000:t=q:w=1:g=3.0]');
      expect('equalizer'.allMatches(af).length, 1);
    });

    test('长度不足自动补 0，超长自动截断', () {
      expect(buildAudioFilter([6]), 'lavfi=[equalizer=f=31:t=q:w=1:g=6.0]');
      // 超长部分应被忽略（第 11 段及以后不存在）。
      final long = List<double>.filled(20, 0)..[10] = 9;
      expect(buildAudioFilter(long), '');
    });

    test('NaN / Infinity 归零而不是产生非法字符串', () {
      final af = buildAudioFilter([
        double.nan,
        double.infinity,
        double.negativeInfinity,
        0,
        0,
        0,
        0,
        0,
        0,
        6,
      ]);
      expect(af, 'lavfi=[equalizer=f=16000:t=q:w=1:g=6.0]');
      expect(af, isNot(contains('NaN')));
      expect(af, isNot(contains('Infinity')));
    });
  });

  group('normalizeGains', () {
    test('null 返回全 0', () {
      expect(normalizeGains(null), kEqualizerFlatGains);
    });

    test('非数值元素归零，其余保留', () {
      final out = normalizeGains([1, 'x', null, 2.5, true]);
      expect(out.length, kEqualizerBandCount);
      expect(out[0], 1);
      expect(out[1], 0);
      expect(out[2], 0);
      expect(out[3], 2.5);
      expect(out.sublist(5), List<double>.filled(5, 0));
    });

    test('始终返回长度为 10 的列表', () {
      expect(normalizeGains([]).length, kEqualizerBandCount);
      expect(normalizeGains([1, 2, 3]).length, kEqualizerBandCount);
    });
  });

  group('EqualizerPreset', () {
    test('每个预设都恰好 10 段，且不超出增益上限', () {
      for (final p in EqualizerPreset.values) {
        expect(p.gains.length, kEqualizerBandCount, reason: p.name);
        for (final g in p.gains) {
          expect(
            g.abs(),
            lessThanOrEqualTo(kEqualizerGainLimit),
            reason: p.name,
          );
        }
      }
    });

    test('每个预设都有非空中文名', () {
      for (final p in EqualizerPreset.values) {
        expect(p.label.trim(), isNotEmpty);
      }
    });

    test('平坦预设确实是全 0', () {
      expect(isFlat(EqualizerPreset.flat.gains), isTrue);
    });

    test('fromKey 往返，未知 key 返回 null', () {
      for (final p in EqualizerPreset.values) {
        expect(EqualizerPreset.fromKey(p.name), p);
      }
      expect(EqualizerPreset.fromKey('nope'), isNull);
      expect(EqualizerPreset.fromKey(null), isNull);
      expect(EqualizerPreset.fromKey(''), isNull);
    });

    test('match 能识别预设，手拖偏移后不再匹配', () {
      expect(
        EqualizerPreset.match(EqualizerPreset.rock.gains),
        EqualizerPreset.rock,
      );
      final tweaked = [...EqualizerPreset.rock.gains]..[0] += 1.0;
      expect(EqualizerPreset.match(tweaked), isNull);
    });

    test('match 对浮点抖动（0.05 内）不敏感', () {
      final jittered = [...EqualizerPreset.pop.gains]..[0] += 0.02;
      expect(EqualizerPreset.match(jittered), EqualizerPreset.pop);
    });
  });
}
