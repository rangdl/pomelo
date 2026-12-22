import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/context_menu.dart';

void main() {
  Future<void> pumpMenuHost(
    WidgetTester tester, {
    required DeviceTier tier,
    required List<AppMenuItem<String>> items,
    void Function(String?)? onDone,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AppResponsiveScope(
          tierOverride: tier,
          bandOverride: WidthBand.md,
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    final picked = await showAppContextMenu<String>(
                      context: context,
                      items: items,
                    );
                    onDone?.call(picked);
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('桌面端：右键菜单走 showMenu，选中后返回并执行回调', (tester) async {
    String? picked;
    var tapped = false;
    await pumpMenuHost(
      tester,
      tier: DeviceTier.desktop,
      items: [
        AppMenuItem(label: '播放', value: 'play', onTap: () => tapped = true),
        AppMenuItem(label: '下一首播放', value: 'next'),
      ],
      onDone: (v) => picked = v,
    );
    expect(find.byType(PopupMenuItem<AppMenuItem<String>>), findsNWidgets(2));
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    expect(tapped, isTrue);
    expect(picked, 'play');
  });

  testWidgets('移动端：同一组菜单项走底部弹层', (tester) async {
    String? picked;
    await pumpMenuHost(
      tester,
      tier: DeviceTier.mobile,
      items: [
        const AppMenuItem(label: '播放', value: 'play'),
        const AppMenuItem(label: '查看专辑', value: 'album'),
      ],
      onDone: (v) => picked = v,
    );
    expect(find.byType(ListTile), findsNWidgets(2));
    await tester.tap(find.text('查看专辑'));
    await tester.pumpAndSettle();
    expect(picked, 'album');
  });

  testWidgets('危险项使用 error 色', (tester) async {
    await pumpMenuHost(
      tester,
      tier: DeviceTier.mobile,
      items: const [AppMenuItem(label: '删除', danger: true, value: 'del')],
    );
    final context = tester.element(find.text('删除'));
    final text = tester.widget<Text>(find.text('删除'));
    expect(text.style?.color, Theme.of(context).colorScheme.error);
  });
}
