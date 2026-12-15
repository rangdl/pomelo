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
    expect(sections.contains(BackupSection.history.key), isTrue);
    expect(sections.contains(BackupSection.library.key), isTrue);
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

  test('凭证开关默认关闭；老配置（无该字段）也按关闭处理', () async {
    expect(const BackupConfig().includeCredentials, isFalse);

    final store = await SettingsStore.open();
    // 模拟旧版本写入的配置：没有 includeCredentials 字段。
    await store.patch({
      'webdav': {'baseUrl': 'https://x', 'username': 'u'},
    });
    final restored = BackupConfig.fromStore(store);
    expect(restored.includeCredentials, isFalse);
  });

  test('凭证开关持久化往返', () async {
    final store = await SettingsStore.open();
    const config = BackupConfig(
      baseUrl: 'https://x',
      username: 'u',
      includeCredentials: true,
    );
    await config.persist(store);

    final reopened = await SettingsStore.open();
    expect(BackupConfig.fromStore(reopened).includeCredentials, isTrue);
  });

  group('恢复范围与备份范围相互独立', () {
    test('未配置时两者都按默认勾选', () {
      const config = BackupConfig();
      expect(
        config.effectiveRestoreSections,
        config.effectiveSections,
        reason: '没单独设过恢复范围时，默认值与备份范围一致',
      );
      expect(config.effectiveRestoreSections.contains('font'), isFalse);
    });

    test('改备份范围不影响恢复范围', () async {
      final store = await SettingsStore.open();
      const config = BackupConfig(
        baseUrl: 'https://x',
        username: 'u',
        selectedSections: {'settings'},
        restoreSections: {'favorites', 'history'},
      );
      await config.persist(store);

      final reopened = BackupConfig.fromStore(await SettingsStore.open());
      expect(reopened.effectiveSections, {'settings'});
      expect(reopened.effectiveRestoreSections, {
        'favorites',
        'history',
        'library',
      });
    });

    test('持久化往返：两个范围各存各的', () async {
      final store = await SettingsStore.open();
      const config = BackupConfig(
        baseUrl: 'https://x',
        username: 'u',
        selectedSections: {'settings', 'favorites', 'history', 'plugins'},
        restoreSections: {'plugins'},
      );
      await config.persist(store);

      final reopened = BackupConfig.fromStore(await SettingsStore.open());
      expect(reopened.selectedSections, {
        'settings',
        'favorites',
        'history',
        'plugins',
      });
      expect(reopened.restoreSections, {'plugins'});
    });

    test('老配置（没有 restoreScope）→ 恢复范围走默认', () async {
      final store = await SettingsStore.open();
      await store.patch({
        'webdav': {
          'baseUrl': 'https://x',
          'username': 'u',
          'scope': {'settings': true, 'favorites': false},
        },
      });
      final config = BackupConfig.fromStore(store);
      expect(config.effectiveSections, {'settings'});
      // restoreScope 缺失 → 空集合 → 默认值（含 settings/favorites/...）
      expect(config.restoreSections, isEmpty);
      expect(config.effectiveRestoreSections.contains('favorites'), isTrue);
    });

    test('改恢复范围不会动备份范围', () async {
      final store = await SettingsStore.open();
      const base = BackupConfig(
        selectedSections: {'settings'},
        restoreSections: {'favorites'},
      );
      final next = base.copyWith(
        restoreSections: {...base.effectiveRestoreSections, 'history'},
      );
      await next.persist(store);

      final reopened = BackupConfig.fromStore(await SettingsStore.open());
      expect(reopened.effectiveSections, {'settings'}, reason: '备份范围不变');
      expect(reopened.effectiveRestoreSections, {
        'favorites',
        'history',
        'library',
      });
    });
  });
}
