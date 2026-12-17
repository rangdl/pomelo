import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/app/scroll_behavior.dart';
import 'package:pomelo/app/theme.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/ui/tokens.dart';
import 'package:pomelo/shared/widgets/settings_item.dart';
import 'package:pomelo/shared/widgets/track_tile.dart';
import 'package:pomelo/shared/widgets/text_filter_button.dart';

void main() {
  group('桌面滚动条', () {
    Future<void> pumpList(WidgetTester tester, DeviceTier tier) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: pomeloTheme(Brightness.light, const Color(0xFF3B82F6)),
          scrollBehavior: const PomeloScrollBehavior(),
          home: AppResponsiveScope(
            tierOverride: tier,
            bandOverride: WidthBand.md,
            child: Scaffold(
              body: ListView.builder(
                itemCount: 40,
                itemBuilder: (_, i) => ListTile(title: Text('行 $i')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('desktop 显示可拖动 Scrollbar', (tester) async {
      await pumpList(tester, DeviceTier.desktop);
      expect(find.byType(Scrollbar), findsOneWidget);
    });

    testWidgets('mobile 不显示 Scrollbar', (tester) async {
      await pumpList(tester, DeviceTier.mobile);
      expect(find.byType(Scrollbar), findsNothing);
    });

    testWidgets('tablet 不显示 Scrollbar', (tester) async {
      await pumpList(tester, DeviceTier.tablet);
      expect(find.byType(Scrollbar), findsNothing);
    });

    testWidgets('横向滚动列表不挂竖向滚动条', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          scrollBehavior: const PomeloScrollBehavior(),
          home: AppResponsiveScope(
            tierOverride: DeviceTier.desktop,
            bandOverride: WidthBand.md,
            child: Scaffold(
              body: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: 20,
                itemBuilder: (_, i) => SizedBox(width: 80, child: Text('$i')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Scrollbar), findsNothing);
    });
  });

  group('悬停态令牌与主题', () {
    test('主题 hoverColor 使用 AppInteraction 令牌', () {
      final theme = pomeloTheme(Brightness.light, const Color(0xFF3B82F6));
      expect(theme.hoverColor, AppInteraction.hoverOverlay(theme.colorScheme));
      expect(
        theme.highlightColor,
        AppInteraction.pressedOverlay(theme.colorScheme),
      );
    });

    test('主题 scrollbarTheme 按悬停状态切换粗细与颜色', () {
      final theme = pomeloTheme(Brightness.dark, const Color(0xFF3B82F6));
      final sb = theme.scrollbarTheme;
      expect(
        sb.thickness?.resolve({}),
        AppScrollbar.thickness,
      );
      expect(
        sb.thickness?.resolve({WidgetState.hovered}),
        AppScrollbar.thicknessHover,
      );
      expect(
        sb.thumbColor?.resolve({}),
        AppScrollbar.thumb(theme.colorScheme),
      );
      expect(
        sb.thumbColor?.resolve({WidgetState.hovered}),
        AppScrollbar.thumbHover(theme.colorScheme),
      );
      expect(sb.interactive, isTrue);
    });
  });


  group('列表行桌面悬停', () {
    Future<void> pumpRow(WidgetTester tester, Widget child) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: pomeloTheme(Brightness.light, const Color(0xFF3B82F6)),
          home: AppResponsiveScope(
            tierOverride: DeviceTier.desktop,
            bandOverride: WidthBand.md,
            child: Scaffold(body: Center(child: child)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('TrackTile 悬停时显示点击指针并使用主题 hover 色', (tester) async {
      await pumpRow(
        tester,
        TrackTile(
          item: const Track(title: '测试歌曲', artists: ['歌手']),
          onTap: () {},
        ),
      );
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.byType(TrackTile)));
      await tester.pumpAndSettle();

      final tile = tester.widget<ListTile>(find.byType(ListTile));
      expect(tile.hoverColor, isNull);
      final ink = tester.widget<InkWell>(
        find.descendant(
          of: find.byType(TrackTile),
          matching: find.byType(InkWell),
        ),
      );
      // ListTile 由主题统一给了 click 指针（Flutter 桌面默认是箭头）。
      expect(ink.mouseCursor, AppInteraction.clickCursor);
      final context0 = tester.element(find.byType(TrackTile));
      expect(
        Theme.of(context0).listTileTheme.mouseCursor?.resolve({}),
        SystemMouseCursors.click,
      );
      final context = tester.element(find.byType(TrackTile));
      expect(
        Theme.of(context).hoverColor,
        AppInteraction.hoverOverlay(Theme.of(context).colorScheme),
      );
    });

    testWidgets('SettingsItem 同样使用 click 指针', (tester) async {
      await pumpRow(
        tester,
        SettingsItem(
          icon: Icons.settings_rounded,
          title: '设置项',
          onTap: () {},
        ),
      );
      final context = tester.element(find.byType(SettingsItem));
      expect(
        Theme.of(context).listTileTheme.mouseCursor?.resolve({}),
        SystemMouseCursors.click,
      );
    });
  });

  group('自定义控件悬停', () {
    testWidgets('TextFilterButton 桌面悬停时使用主题 hover 色并显示点击指针', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: pomeloTheme(Brightness.light, const Color(0xFF3B82F6)),
          home: AppResponsiveScope(
            tierOverride: DeviceTier.desktop,
            bandOverride: WidthBand.md,
            child: Scaffold(
              body: Center(
                child: TextFilterButton(
                  label: '音乐',
                  selected: true,
                  onTap: () {},
                ),
              ),
            ),
          ),
        ),
      );
      final gesture = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await gesture.addPointer(location: Offset.zero);
      addTearDown(gesture.removePointer);
      await gesture.moveTo(tester.getCenter(find.text('音乐')));
      await tester.pumpAndSettle();

      final inkWell = tester.widget<InkWell>(
        find.descendant(
          of: find.byType(TextFilterButton),
          matching: find.byType(InkWell),
        ),
      );
      // 未显式覆盖颜色，回落到 ThemeData.hoverColor（AppInteraction 令牌）。
      expect(inkWell.hoverColor, isNull);
      final context = tester.element(find.byType(TextFilterButton));
      expect(Theme.of(context).hoverColor, isNot(Colors.transparent));
      final region = tester.widget<MouseRegion>(
        find.descendant(
          of: find.byType(TextFilterButton),
          matching: find.byType(MouseRegion),
        ),
      );
      expect(region.cursor, SystemMouseCursors.click);
    });
  });
}
