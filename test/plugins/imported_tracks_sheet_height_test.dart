import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/application/plugin_content_service.dart';
import 'package:pomelo/features/plugins/presentation/plugin_install_flow.dart';
import 'package:pomelo/features/plugins/presentation/plugin_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/ui/tokens.dart';

/// 假的内容服务：只覆盖分享链接导入，返回固定曲目。
class _FakeContent extends PluginContentService {
  _FakeContent(super.ref, this.tracks);

  final List<Track> tracks;

  @override
  Future<List<Track>> importShared(String url) async => tracks;
}

/// 「已导入 N 首」弹层的高度回归：
/// 少量歌曲时按内容收缩（不再写死 420），长列表才封顶并在内部滚动。
void main() {
  Future<void> openSheet(
    WidgetTester tester, {
    required List<Track> tracks,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final flows = <PluginInstallFlow>[];
    addTearDown(() {
      for (final flow in flows) {
        flow.dispose();
      }
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginListProvider.overrideWith((ref) async => const []),
          pluginContentServiceProvider.overrideWith(
            (ref) => _FakeContent(ref, tracks),
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    final flow = PluginInstallFlow(
                      ref: ref,
                      context: context,
                      onBusy: (_) {},
                    );
                    flows.add(flow);
                    flow.importShared();
                  },
                  child: const Text('触发导入'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('触发导入'));
    await tester.pumpAndSettle();

    // 第一个弹层：粘贴分享链接。
    await tester.enterText(find.byType(TextField), 'https://example.com/list');
    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();
  }

  testWidgets('少量导入结果时弹层按内容收缩，小于原来写死的 420', (tester) async {
    await openSheet(
      tester,
      tracks: const [
        Track(title: '歌曲一'),
        Track(title: '歌曲二'),
      ],
    );

    expect(find.text('已导入 2 首'), findsOneWidget);
    expect(find.text('歌曲一'), findsOneWidget);
    final sheetHeight = tester.getSize(find.byType(BottomSheet)).height;
    expect(sheetHeight, lessThan(420), reason: '两首歌不该占原来写死的 420 高度');
    expect(tester.takeException(), isNull);
  });

  testWidgets('长导入结果列表封顶在 72% 屏高内且可滚动', (tester) async {
    await openSheet(
      tester,
      tracks: [for (var i = 0; i < 40; i++) Track(title: '歌曲 $i')],
    );

    expect(find.text('已导入 40 首'), findsOneWidget);
    final list = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(ListView),
    );
    expect(list, findsOneWidget);
    final listHeight = tester.getSize(list).height;
    expect(
      listHeight,
      lessThanOrEqualTo(844 * AppLayout.mobileListSheetHeightFactor + 1),
      reason: '长列表应封顶并在内部滚动',
    );
    expect(listHeight, greaterThan(100));
    expect(tester.takeException(), isNull);
  });
}
