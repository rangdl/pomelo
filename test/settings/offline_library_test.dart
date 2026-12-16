import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/shared/settings/offline_library.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider({
    required this.support,
    required this.documents,
    required this.downloads,
  });

  final String support;
  final String documents;
  final String? downloads;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;

  @override
  Future<String?> getDownloadsPath() async => downloads;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_offline_lib');
    PathProviderPlatform.instance = _FakePathProvider(
      support: tmp.path,
      documents: '${tmp.path}/docs',
      downloads: '${tmp.path}/downloads',
    );
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('resolveLocalLibraryDirectory', () {
    test('自定义路径优先，不再拼 PomeloMusic', () async {
      final dir = await resolveLocalLibraryDirectory(
        customPath: '  ${tmp.path}/custom  ',
      );
      expect(dir.path, '${tmp.path}/custom');
    });

    test('自定义路径为空字符串时使用默认目录', () async {
      final dir = await resolveLocalLibraryDirectory(customPath: '   ');
      expect(dir.path, endsWith(kLocalLibraryFolderName));
    });

    test('默认目录在平台根目录下再建 PomeloMusic', () async {
      final dir = await resolveLocalLibraryDirectory();
      expect(dir.path, contains(kLocalLibraryFolderName));
      expect(
        dir.path,
        '${(await defaultLocalLibraryRoot()).path}${Platform.pathSeparator}$kLocalLibraryFolderName',
      );
    });
  });

  group('Notifier 持久化与还原', () {
    Future<ProviderContainer> container() async {
      final store = await SettingsStore.open();
      final c = ProviderContainer(
        overrides: [settingsStoreProvider.overrideWithValue(store)],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('边听边存开关默认关闭，set 后持久化', () async {
      final c = await container();
      expect(c.read(offlineLibraryEnabledProvider), isFalse);

      await c.read(offlineLibraryEnabledProvider.notifier).set(true);
      expect(c.read(offlineLibraryEnabledProvider), isTrue);

      final reopened = await SettingsStore.open();
      expect(reopened.read<bool>(kOfflineLibraryEnabledKey), isTrue);
    });

    test('自定义路径默认 null，set 后持久化；set(null) 删键', () async {
      final c = await container();
      expect(c.read(localLibraryPathProvider), isNull);

      await c.read(localLibraryPathProvider.notifier).set('  ${tmp.path}/lib ');
      expect(c.read(localLibraryPathProvider), '${tmp.path}/lib');

      final reopened = await SettingsStore.open();
      expect(reopened.read<String>(kLocalLibraryPathKey), '${tmp.path}/lib');

      await c.read(localLibraryPathProvider.notifier).set(null);
      expect(c.read(localLibraryPathProvider), isNull);
      expect(
        (await SettingsStore.open()).read<String>(kLocalLibraryPathKey),
        isNull,
      );
    });

    test('resetToDefault 恢复默认并清掉持久化键', () async {
      final c = await container();
      await c.read(offlineLibraryEnabledProvider.notifier).set(true);
      await c.read(localLibraryPathProvider.notifier).set('${tmp.path}/lib');

      await c.read(offlineLibraryEnabledProvider.notifier).resetToDefault();
      await c.read(localLibraryPathProvider.notifier).resetToDefault();

      expect(c.read(offlineLibraryEnabledProvider), isFalse);
      expect(c.read(localLibraryPathProvider), isNull);
      final reopened = await SettingsStore.open();
      expect(reopened.read<bool>(kOfflineLibraryEnabledKey), isNull);
      expect(reopened.read<String>(kLocalLibraryPathKey), isNull);
    });
  });
}
