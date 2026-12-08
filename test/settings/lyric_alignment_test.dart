import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/settings/lyric_alignment.dart';

/// 歌词对齐设置的单测。
///
/// 重点是默认值：老用户升级后不该因为新增设置项而改变观感。
void main() {
  group('LyricAlignment', () {
    test('默认居中', () {
      expect(LyricAlignment.defaults, LyricAlignment.center);
      expect(LyricAlignment.fromName(null), LyricAlignment.center);
    });

    test('未知值回退默认，不抛异常', () {
      // 备份恢复可能带来旧版本或手改过的 settings.json。
      expect(LyricAlignment.fromName('justify'), LyricAlignment.center);
      expect(LyricAlignment.fromName(''), LyricAlignment.center);
    });

    test('按 name 正确解析三个取值', () {
      expect(LyricAlignment.fromName('left'), LyricAlignment.left);
      expect(LyricAlignment.fromName('center'), LyricAlignment.center);
      expect(LyricAlignment.fromName('right'), LyricAlignment.right);
    });

    test('每个取值都有可用的 TextAlign', () {
      expect(LyricAlignment.left.textAlign, TextAlign.left);
      expect(LyricAlignment.center.textAlign, TextAlign.center);
      expect(LyricAlignment.right.textAlign, TextAlign.right);
    });

    test('三个取值都有中文标签', () {
      for (final v in LyricAlignment.values) {
        expect(v.label, isNotEmpty);
      }
    });
  });
}
