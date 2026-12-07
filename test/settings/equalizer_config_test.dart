import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/equalizer.dart';
import 'package:pomelo/shared/settings/equalizer.dart';

void main() {
  group('EqualizerConfig.fromJson', () {
    test('null / 非 Map 一律回退默认（关闭 + 平坦）', () {
      for (final raw in [null, 42, 'x', <dynamic>[]]) {
        final c = EqualizerConfig.fromJson(raw);
        expect(c.enabled, isFalse);
        expect(c.gains, kEqualizerFlatGains);
        expect(c.presetKey, isNull);
      }
    });

    test('空 Map 回退默认', () {
      final c = EqualizerConfig.fromJson(<String, dynamic>{});
      expect(c.enabled, isFalse);
      expect(c.gains, kEqualizerFlatGains);
    });

    test('正常往返：toJson → fromJson', () {
      const c = EqualizerConfig(
        enabled: true,
        gains: [3, 2, 1, 0, -1, -2, 0, 1, 2, 3],
        presetKey: null,
      );
      final back = EqualizerConfig.fromJson(c.toJson());
      expect(back.enabled, isTrue);
      expect(back.gains, c.gains);
      expect(back.presetKey, isNull);
    });

    test('预设 round-trip 保留 presetKey', () {
      final c = EqualizerConfig(
        enabled: true,
        gains: EqualizerPreset.rock.gains,
        presetKey: EqualizerPreset.rock.name,
      );
      final back = EqualizerConfig.fromJson(c.toJson());
      expect(back.presetKey, 'rock');
      expect(back.gains, EqualizerPreset.rock.gains);
    });

    test('gains 长度不对：补 0 / 截断，仍是 10 段', () {
      final short = EqualizerConfig.fromJson({
        'gains': [6, 3],
      });
      expect(short.gains.length, kEqualizerBandCount);
      expect(short.gains[0], 6);
      expect(short.gains[1], 3);
      expect(short.gains.sublist(2), List<double>.filled(8, 0));

      final long = EqualizerConfig.fromJson({
        'gains': List<int>.generate(20, (i) => i),
      });
      expect(long.gains.length, kEqualizerBandCount);
    });

    test('gains 元素类型不对：非数值归零，不抛异常', () {
      final c = EqualizerConfig.fromJson({
        'gains': [1, 'x', null, true, 2, {}, [], 0, 0, 0],
      });
      expect(c.gains[0], 1);
      expect(c.gains[1], 0);
      expect(c.gains[4], 2);
    });

    test('gains 超界被钳制到 ±12', () {
      final c = EqualizerConfig.fromJson({
        'gains': [999, -999, 0, 0, 0, 0, 0, 0, 0, 0],
      });
      expect(c.gains[0], kEqualizerGainLimit);
      expect(c.gains[1], -kEqualizerGainLimit);
    });

    test('preset key 与 gains 不一致时丢弃 key（以增益为准）', () {
      // 声称是 rock，但增益是平坦的 —— 不可信，按自定义处理。
      final c = EqualizerConfig.fromJson({
        'preset': 'rock',
        'gains': kEqualizerFlatGains,
      });
      expect(c.presetKey, isNull);
    });

    test('未知 preset key 被忽略', () {
      final c = EqualizerConfig.fromJson({
        'preset': 'nonexistent',
        'gains': kEqualizerFlatGains,
      });
      expect(c.presetKey, isNull);
    });

    test('enabled 只认布尔 true，字符串 "true" 不算', () {
      expect(EqualizerConfig.fromJson({'enabled': true}).enabled, isTrue);
      expect(EqualizerConfig.fromJson({'enabled': 'true'}).enabled, isFalse);
      expect(EqualizerConfig.fromJson({'enabled': 1}).enabled, isFalse);
    });
  });

  group('EqualizerConfig.copyWith', () {
    test('clearPreset 能清空预设', () {
      final c = EqualizerConfig(
        gains: EqualizerPreset.rock.gains,
        presetKey: 'rock',
      );
      expect(c.copyWith(clearPreset: true).presetKey, isNull);
    });

    test('不传的字段保持不变', () {
      final c = const EqualizerConfig(enabled: true, presetKey: null);
      final next = c.copyWith(gains: [1, 1, 1, 1, 1, 1, 1, 1, 1, 1]);
      expect(next.enabled, isTrue);
      expect(next.gains.first, 1);
    });
  });
}
