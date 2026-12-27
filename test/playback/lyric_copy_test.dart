import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/lrc_parser.dart';
import 'package:pomelo/features/playback/presentation/lyric_copy.dart';
import 'package:pomelo/features/playback/presentation/lyric_scroll_view.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/settings/settings_store.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final first = const LyricLine(
    Duration(seconds: 1),
    '第一句',
    translation: 'First line',
    romanization: 'Di Yi Ju',
  );
  final second = const LyricLine(Duration(seconds: 5), '第二句');

  group('复制文本构造', () {
    test('单行按显示模式带上翻译 / 音译', () {
      expect(lyricLineCopyText(first), '第一句\nFirst line\nDi Yi Ju');
      expect(
        lyricLineCopyText(first, includeTranslation: false),
        '第一句\nDi Yi Ju',
      );
      expect(
        lyricLineCopyText(first, includeRomanization: false),
        '第一句\nFirst line',
      );
      expect(
        lyricLineCopyText(
          first,
          includeTranslation: false,
          includeRomanization: false,
        ),
        '第一句',
      );
      expect(lyricLineCopyText(second), '第二句');
    });

    test('整段按顺序拼接全部行并跳过空行', () {
      expect(
        lyricAllCopyText([first, second]),
        '第一句\nFirst line\nDi Yi Ju\n第二句',
      );
      expect(
        lyricAllCopyText(
          [first, const LyricLine(Duration(seconds: 9), '   ')],
          includeTranslation: false,
          includeRomanization: false,
        ),
        '第一句',
      );
    });
  });

  group('歌词区长按复制菜单', () {
    late Directory tmp;
    late SettingsStore store;

    setUp(() async {
      toastification.managers.clear();
      tmp = await Directory.systemTemp.createTemp('pomelo_lyric_copy');
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
      store = await SettingsStore.open();
    });

    tearDown(() async {
      TopToast.dismiss();
      toastification.managers.clear();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    Future<List<String>> pumpAndCaptureClipboard(WidgetTester tester) async {
      final copied = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = Map<String, Object?>.from(call.arguments as Map);
          final text = args['text'];
          if (text is String) copied.add(text);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final positions = StreamController<Duration>.broadcast();
      addTearDown(positions.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            settingsStoreProvider.overrideWithValue(store),
            lyricLinesProvider.overrideWith((ref) async => [first, second]),
          ],
          child: MaterialApp(
            builder: (context, child) => AppResponsiveScope(
              tierOverride: DeviceTier.mobile,
              bandOverride: WidthBand.xs,
              child: TopToastHost(child: child ?? const SizedBox.shrink()),
            ),
            home: Scaffold(
              backgroundColor: Colors.black,
              body: SizedBox(
                width: 240,
                height: 400,
                child: LyricScrollView(positionStream: positions.stream),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return copied;
    }

    testWidgets('长按歌词行弹出菜单，可复制这一行与整段歌词', (tester) async {
      final copied = await pumpAndCaptureClipboard(tester);

      await tester.longPress(find.text('第二句'));
      await tester.pumpAndSettle();
      expect(find.text('复制这一行'), findsOneWidget);
      expect(find.text('复制全部歌词'), findsOneWidget);

      await tester.tap(find.text('复制这一行'));
      await tester.pumpAndSettle();
      expect(copied, ['第二句']);
      TopToast.dismiss();
      await tester.pumpAndSettle();

      await tester.longPress(find.text('第一句'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制全部歌词'));
      await tester.pumpAndSettle();
      expect(copied, ['第二句', '第一句\n第二句']);
      TopToast.dismiss();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
