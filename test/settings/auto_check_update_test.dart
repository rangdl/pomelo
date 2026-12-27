import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/shared/settings/auto_check_update.dart';
import 'package:pomelo/shared/settings/reset_defaults.dart';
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
    tmp = await Directory.systemTemp.createTemp('pomelo_auto_check_update');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<ProviderContainer> container() async {
    final store = await SettingsStore.open();
    final c = ProviderContainer(
      overrides: [settingsStoreProvider.overrideWithValue(store)],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('默认关闭', () async {
    final c = await container();
    expect(c.read(autoCheckUpdateProvider), isFalse);
  });

  test('开启后落盘，重新打开仍是开启', () async {
    final c = await container();
    await c.read(autoCheckUpdateProvider.notifier).set(true);
    expect(c.read(autoCheckUpdateProvider), isTrue);

    final reopened = await container();
    expect(reopened.read(autoCheckUpdateProvider), isTrue);
  });

  test('恢复默认值：状态归 false 且清掉持久化键', () async {
    final c = await container();
    await c.read(autoCheckUpdateProvider.notifier).set(true);
    await c.read(autoCheckUpdateProvider.notifier).resetToDefault();
    expect(c.read(autoCheckUpdateProvider), isFalse);

    final store = await SettingsStore.open();
    expect(store.read<bool>(kAutoCheckUpdateKey), isNull);
  });

  test('参与一键还原白名单', () {
    expect(resettableSettingsKeys, contains(kAutoCheckUpdateKey));
  });
}
