import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_config.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_backup_config');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('effectiveSections：未配置范围时按默认勾选（字体默认不选）', () {
    const config = BackupConfig();
    final sections = config.effectiveSections;
    expect(sections.contains(BackupSection.settings.key), isTrue);
    expect(sections.contains(BackupSection.favorites.key), isTrue);
    expect(sections.contains(BackupSection.font.key), isFalse);
  });

  test('isConfigured：地址与用户名都非空才为 true', () {
    expect(const BackupConfig().isConfigured, isFalse);
    expect(const BackupConfig(baseUrl: 'https://x').isConfigured, isFalse);
    expect(
      const BackupConfig(baseUrl: 'https://x', username: 'u').isConfigured,
      isTrue,
    );
  });

  test('持久化与还原：地址/用户名/范围往返一致', () async {
    final store = await SettingsStore.open();
    final config = BackupConfig(
      baseUrl: 'https://dav.example.com/dav',
      username: 'alice',
      selectedSections: {'settings', 'plugins'},
    );
    await config.persist(store);

    // 重新打开 store 读取，模拟重启。
    final reopened = await SettingsStore.open();
    final restored = BackupConfig.fromStore(reopened);
    expect(restored.baseUrl, 'https://dav.example.com/dav');
    expect(restored.username, 'alice');
    expect(restored.selectedSections, {'settings', 'plugins'});
  });

  test('无 webdav 字段时 fromStore 返回默认空配置', () async {
    final store = await SettingsStore.open();
    final config = BackupConfig.fromStore(store);
    expect(config.isConfigured, isFalse);
    expect(config.selectedSections, isEmpty);
  });
}
