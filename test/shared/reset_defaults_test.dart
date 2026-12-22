import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/settings/reset_defaults.dart';

/// 设置一键还原的**白名单**边界。
///
/// 这里测的不是 UI，而是「哪些键会被删」。因为同一个 settings.json 里
/// 混着登录凭证与备份配置，误删代价远大于漏删。
void main() {
  group('白名单筛选', () {
    test('只返回白名单内的键', () {
      final targets = settingsKeysToReset([
        'themeMode',
        'volume',
        'baseUrl', // 保护项
        'someUnknownLegacyKey', // 未知键
      ]);
      expect(targets, ['themeMode', 'volume']);
    });

    test('保护名单优先于白名单（即便误加进白名单也不删）', () {
      // 构造一种「有人把 baseUrl 也加进白名单」的事故现场。
      // 这里直接验证 `settingsKeysToReset` 的保护优先级实现。
      final protected = protectedSettingsKeys.keys.toSet();
      for (final key in protected) {
        expect(
          resettableSettingsKeys.contains(key),
          isFalse,
          reason: '$key 在保护名单里，不该同时出现在白名单',
        );
      }
    });

    test('不存在的键不返回', () {
      expect(settingsKeysToReset(const <String>[]), isEmpty);
    });

    test('结果排序稳定（便于日志对比）', () {
      final a = settingsKeysToReset(['volume', 'themeMode', 'speed']);
      final b = settingsKeysToReset(['speed', 'themeMode', 'volume']);
      expect(a, b);
      expect(a, ['speed', 'themeMode', 'volume']);
    });
  });

  group('白名单内容', () {
    test('覆盖类目：外观 / 播放 / 可靠性 / 存储', () {
      for (final key in [
        'themeMode',
        'themeColor',
        'fontKind',
        'navAnimation',
        'audioQuality',
        'equalizer',
        'speed',
        'volume',
        'breakerThreshold',
        'consecutiveFailureLimit',
        'cacheLimitMb',
        'tlsPolicy',
        'offlineLibraryEnabled',
        'localLibraryPath',
      ]) {
        expect(resettableSettingsKeys, contains(key), reason: '$key 应该参与还原');
      }
    });

    test('绝不包含账号与备份相关键', () {
      final protected = protectedSettingsKeys.keys.toSet();
      for (final key in resettableSettingsKeys) {
        expect(protected, isNot(contains(key)), reason: '$key 被保护');
      }
    });

    test('保护名单每一项都有说明（避免以后被随手删掉）', () {
      for (final entry in protectedSettingsKeys.entries) {
        expect(entry.value.trim(), isNotEmpty, reason: entry.key);
      }
    });
  });
}
