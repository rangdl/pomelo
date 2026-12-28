import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/shared/settings/lyric_color.dart';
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
    tmp = await Directory.systemTemp.createTemp('pomelo_lyric_color');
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

  group('LyricColorMode', () {
    test('默认跟随主题', () {
      expect(LyricColorMode.defaults, LyricColorMode.followTheme);
      expect(LyricColorMode.fromName(null), LyricColorMode.followTheme);
    });

    test('未知值回退默认，不抛异常', () {
      // 备份恢复可能带来旧版本或手改过的 settings.json。
      expect(LyricColorMode.fromName('black'), LyricColorMode.followTheme);
      expect(LyricColorMode.fromName(''), LyricColorMode.followTheme);
    });

    test('每个取值都有中文标签，固定色都带不透明色值', () {
      for (final v in LyricColorMode.values) {
        expect(v.label, isNotEmpty);
        if (v == LyricColorMode.followTheme) {
          expect(v.color, isNull, reason: '跟随主题没有固定色，运行时取主题色');
        } else {
          expect(v.color, isNotNull, reason: '${v.name} 应该有固定色');
        }
      }
    });
  });

  group('LyricPalette', () {
    const scheme = ColorScheme.light(primary: Color(0xFF3B82F6));

    test('跟随主题时取主题色，各层级只差不透明度', () {
      final p = LyricPalette.resolve(LyricColorMode.followTheme, scheme);
      expect(p.active, scheme.primary);
      expect(p.idle.a, closeTo(0x8A / 0xFF, 0.001));
      expect(p.translation.a, closeTo(0xB3 / 0xFF, 0.001));
      expect(p.muted.a, closeTo(0x3D / 0xFF, 0.001));
      // 同一基准色派生：RGB 不变。
      expect(p.idle.r, p.active.r);
      expect(p.idle.g, p.active.g);
      expect(p.idle.b, p.active.b);
    });

    test('固定色板不看主题色，直接取枚举里的色值', () {
      final p = LyricPalette.resolve(LyricColorMode.yellow, scheme);
      expect(p.active, LyricColorMode.yellow.color);
      expect(p.active, isNot(scheme.primary));
    });

    test('未唱色不比非当前行正文暗（回到 onMediaLow 的亮度）', () {
      // 回归点：未唱曾借用 onMediaDisabled（24%），比上下行（54%）还暗。
      final p = LyricPalette.resolve(LyricColorMode.white, scheme);
      expect(p.idle.a, greaterThan(0.5));
      expect(p.idle, p.active.withValues(alpha: p.idle.a));
    });
  });

  group('歌词颜色设置持久化', () {
    test('默认跟随主题', () async {
      final c = await openContainer();
      expect(c.read(lyricColorModeProvider), LyricColorMode.followTheme);
    });

    test('写入后重开仍在', () async {
      final c = await openContainer();
      await c.read(lyricColorModeProvider.notifier).set(LyricColorMode.pink);

      final reopened = await openContainer();
      expect(reopened.read(lyricColorModeProvider), LyricColorMode.pink);
    });

    test('resetToDefault 恢复默认并清掉持久化键', () async {
      final c = await openContainer();
      final notifier = c.read(lyricColorModeProvider.notifier);
      await notifier.set(LyricColorMode.cyan);

      await notifier.resetToDefault();
      expect(c.read(lyricColorModeProvider), LyricColorMode.followTheme);
      final reopened = await SettingsStore.open();
      expect(reopened.read<Object>('lyricColor'), isNull);
    });

    test('歌词颜色键加入一键还原白名单', () {
      expect(settingsKeysToReset(['lyricColor', 'baseUrl']), ['lyricColor']);
    });
  });
}
