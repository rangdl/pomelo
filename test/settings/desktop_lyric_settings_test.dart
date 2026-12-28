import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/shared/settings/desktop_lyric.dart';
import 'package:pomelo/shared/settings/reset_defaults.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.support);

  final String support;

  @override
  Future<String?> getApplicationSupportPath() async => support;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_desktop_lyric');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<ProviderContainer> openContainer() async {
    final store = await SettingsStore.open();
    final container = ProviderContainer(
      overrides: [settingsStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    return container;
  }

  group('桌面歌词设置持久化', () {
    test('默认关闭且样式为默认档位', () async {
      final c = await openContainer();
      expect(
        c.read(desktopLyricSettingsProvider),
        const DesktopLyricSettings(),
      );
      final s = c.read(desktopLyricSettingsProvider);
      expect(s.enabled, isFalse);
      expect(s.fontSize, DesktopLyricFontSize.medium);
      expect(s.textColor, DesktopLyricColor.white);
      expect(s.strokeColor, DesktopLyricColor.black);
      expect(s.hasSavedPosition, isFalse);
    });

    test('各设置项与拖动位置写入后重开仍在', () async {
      final c = await openContainer();
      final notifier = c.read(desktopLyricSettingsProvider.notifier);
      await notifier.setEnabled(true);
      await notifier.setLocked(true);
      await notifier.setClickThrough(true);
      await notifier.setFontSize(DesktopLyricFontSize.large);
      await notifier.setTextColor(DesktopLyricColor.yellow);
      await notifier.setStrokeColor(DesktopLyricColor.cyan);
      await notifier.savePosition(100.04, 200.06);

      final reopened = await openContainer();
      final s = reopened.read(desktopLyricSettingsProvider);
      expect(s.enabled, isTrue);
      expect(s.locked, isTrue);
      expect(s.clickThrough, isTrue);
      expect(s.fontSize, DesktopLyricFontSize.large);
      expect(s.textColor, DesktopLyricColor.yellow);
      expect(s.strokeColor, DesktopLyricColor.cyan);
      expect(s.positionX, closeTo(100.0, 0.001));
      expect(s.positionY, closeTo(200.1, 0.001));
      expect(s.hasSavedPosition, isTrue);
    });

    test('resetToDefault 恢复默认并清掉持久化键', () async {
      final c = await openContainer();
      final notifier = c.read(desktopLyricSettingsProvider.notifier);
      await notifier.setEnabled(true);
      await notifier.setFontSize(DesktopLyricFontSize.huge);
      await notifier.savePosition(10, 20);

      await notifier.resetToDefault();
      expect(
        c.read(desktopLyricSettingsProvider),
        const DesktopLyricSettings(),
      );
      final reopened = await SettingsStore.open();
      for (final key in desktopLyricSettingsKeys) {
        expect(reopened.read<Object>(key), isNull, reason: '$key 应被清除');
      }
    });

    test('桌面歌词键加入一键还原白名单', () {
      final targets = settingsKeysToReset([
        ...desktopLyricSettingsKeys,
        'baseUrl',
      ]);
      expect(targets, desktopLyricSettingsKeys.toList()..sort());
    });
  });
}
