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
  });
}
