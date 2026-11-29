import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/domain/plugin_record.dart';

PluginRecord _record({
  String id = 'p',
  String version = '1.0.0',
  bool enabled = true,
  bool allowFallback = false,
  bool disableResolve = false,
  List<String>? userSourceKeys,
  List<String> sourceKeys = const [],
  String cacheControl = '',
  Map<String, String> userVariables = const {},
  List<Map<String, dynamic>> userVariableDefs = const [],
  Map<String, List<String>> hints = const {},
}) {
  return PluginRecord(
    id: id,
    name: id,
    platform: id,
    version: version,
    source: 'src-$version',
    enabled: enabled,
    allowFallback: allowFallback,
    disableResolve: disableResolve,
    userSourceKeys: userSourceKeys,
    sourceKeys: sourceKeys,
    cacheControl: cacheControl,
    userVariables: userVariables,
    userVariableDefs: userVariableDefs,
    hints: hints,
  );
}

void main() {
  group('插件更新保留用户设置', () {
    test('启用状态、兜底开关、手动音源标识都不被覆盖', () {
      final existing = _record(
        enabled: false,
        allowFallback: true,
        disableResolve: true,
        userSourceKeys: const ['kg', 'tx'],
      );
      // 新版脚本：默认值全是我行我素的那一套。
      final incoming = _record(version: '2.0.0', allowFallback: false);

      final merged = PluginRepository.mergeUserSettings(
        incoming,
        existing: existing,
      );

      expect(merged.version, '2.0.0');
      expect(merged.enabled, isFalse);
      expect(merged.allowFallback, isTrue);
      expect(merged.disableResolve, isTrue);
      expect(merged.userSourceKeys, ['kg', 'tx']);
    });

    test('脚本自身的字段以新版本为准', () {
      final existing = _record(sourceKeys: const ['old']);
      final incoming = _record(version: '2.0.0', sourceKeys: const ['new']);

      final merged = PluginRepository.mergeUserSettings(
        incoming,
        existing: existing,
      );

      expect(merged.version, '2.0.0');
      expect(merged.sourceKeys, ['new']);
      expect(merged.source, 'src-2.0.0');
    });

    test('全新安装时保留插件默认值', () {
      final incoming = _record(allowFallback: false);
      final merged = PluginRepository.mergeUserSettings(incoming);
      expect(merged.enabled, isTrue);
      expect(merged.allowFallback, isFalse);
      expect(merged.userSourceKeys, isNull);
    });

    test('插件变量：定义随新版本走，用户填的值保留', () {
      final existing = _record(
        userVariables: const {'musicSource': 'tidal'},
        userVariableDefs: const [
          {'key': 'musicSource', 'name': '音源'},
        ],
      );
      final incoming = _record(
        version: '2.0.0',
        userVariableDefs: const [
          {'key': 'musicSource', 'name': '音源'},
          {'key': 'token', 'name': '令牌'},
        ],
      );

      final merged = PluginRepository.mergeUserSettings(
        incoming,
        existing: existing,
      );

      // 用户已填的值不能被插件更新冲掉。
      expect(merged.userVariables, {'musicSource': 'tidal'});
      // 变量定义以新版本为准（新增了 token）。
      expect(merged.userVariableDefs, hasLength(2));
    });

    test('hints 以新版本为准（导入提示属于脚本文案）', () {
      final existing = _record(
        hints: const {
          'importMusicSheet': ['旧提示'],
        },
      );
      final incoming = _record(
        version: '2.0.0',
        hints: const {
          'importMusicSheet': ['新提示'],
        },
      );
      final merged = PluginRepository.mergeUserSettings(
        incoming,
        existing: existing,
      );
      expect(merged.hints['importMusicSheet'], ['新提示']);
    });

    test('cacheControl 以脚本为准，并据此判定是否禁用链接缓存', () {
      final existing = _record(cacheControl: 'no-cache');
      final incoming = _record(version: '2.0.0', cacheControl: 'no-store');
      final merged = PluginRepository.mergeUserSettings(
        incoming,
        existing: existing,
      );
      expect(merged.cacheControl, 'no-store');
      expect(merged.disableLinkCache, isTrue);
    });
  });

  group('PluginRecord JSON 往返', () {
    test('cacheControl 与用户变量都能持久化', () {
      final record = _record(
        cacheControl: 'no-store',
        userVariables: const {'musicSource': 'tidal'},
        userVariableDefs: const [
          {'key': 'musicSource', 'name': '音源', 'hint': '默认 netease'},
        ],
      );
      final restored = PluginRecord.fromJson(record.toJson());
      expect(restored.cacheControl, 'no-store');
      expect(restored.disableLinkCache, isTrue);
      expect(restored.userVariables, {'musicSource': 'tidal'});
      expect(restored.userVariableDefs.single['key'], 'musicSource');
    });

    test('hints 能持久化并往返', () {
      final record = _record(
        hints: const {
          'importMusicSheet': ['版权提示', '第二行'],
        },
      );
      final restored = PluginRecord.fromJson(record.toJson());
      expect(restored.hints['importMusicSheet'], ['版权提示', '第二行']);
    });

    test('老数据没有新字段时给出安全默认值', () {
      final restored = PluginRecord.fromJson({
        'id': 'old',
        'name': 'old',
        'platform': 'old',
        'version': '1.0.0',
      });
      expect(restored.cacheControl, '');
      expect(restored.disableLinkCache, isFalse);
      expect(restored.userVariables, isEmpty);
      expect(restored.userVariableDefs, isEmpty);
      expect(restored.hints, isEmpty);
    });
  });
}
