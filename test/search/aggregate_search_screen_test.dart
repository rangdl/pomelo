import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/domain/plugin_record.dart';
import 'package:pomelo/features/plugins/presentation/plugin_picker_button.dart';
import 'package:pomelo/features/plugins/presentation/plugin_providers.dart';
import 'package:pomelo/features/search/presentation/search_providers.dart';
import 'package:pomelo/features/search/presentation/search_view.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/settings/settings_store.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:pomelo/shared/widgets/track_tile.dart';
import 'package:toastification/toastification.dart';

PluginRecord plugin(String id, String name) => PluginRecord(
  id: id,
  name: name,
  platform: id,
  version: '1.0.0',
  source: '',
  supportedMethods: const ['search'],
);

Track track({
  required String title,
  required String pluginId,
  required String id,
  List<String> artists = const ['周杰伦'],
}) => Track(
  title: title,
  artists: artists,
  trackSources: [TrackSource(id: id, pluginId: pluginId)],
);

void main() {
  late SettingsStore store;

  setUp(() async {
    toastification.managers.clear();
    store = await SettingsStore.open();
  });

  tearDown(() async {
    TopToast.dismiss();
  });

  Future<void> pumpSearch(
    WidgetTester tester, {
    required List<PluginRecord> plugins,
    required String? selectedId,
    required PluginSearchInvoker invoker,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginListProvider.overrideWith((ref) async => plugins),
          selectedSearchPluginInitializerProvider.overrideWithValue(selectedId),
          pluginSearchInvokerProvider.overrideWithValue(invoker),
          settingsStoreProvider.overrideWithValue(store),
          // 搜索结果行里的「更多」按钮会读插件仓库；用永不完成的 Future
          // 让它保持加载态，避免 widget 测试去开真实数据库。
          pluginRepositoryProvider.overrideWith(
            (ref) => Completer<PluginRepository>().future,
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            bandOverride: WidthBand.xs,
            child: TopToastHost(child: child ?? const SizedBox.shrink()),
          ),
          home: const Scaffold(body: SearchView()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> submitQuery(WidgetTester tester, String query) async {
    await tester.enterText(find.byType(TextField), query);
    await tester.pump();
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
  }

  testWidgets('聚合搜索：多音源并行请求、合并去重、标注不可用来源并分页', (tester) async {
    final plugins = [
      plugin('p1', '酷狗源'),
      plugin('p2', 'QQ源'),
      plugin('p3', '坏源'),
    ];
    final calls = <({String pluginId, int page})>[];
    final sunnyA = track(title: '晴天', pluginId: 'p1', id: 'a1');
    final sunnyB = track(title: '晴天', pluginId: 'p2', id: 'b1');
    final qiLiXiang = track(title: '七里香', pluginId: 'p1', id: 'a2');
    final nextPage = track(title: '夜曲', pluginId: 'p1', id: 'a3');

    Future<({List<Object> data, bool isEnd})> invoker(
      PluginRecord plugin, {
      required String query,
      required int page,
      required String type,
    }) async {
      calls.add((pluginId: plugin.id, page: page));
      switch (plugin.id) {
        case 'p1':
          return page == 1
              ? (data: <Object>[sunnyA, qiLiXiang], isEnd: false)
              : (data: <Object>[nextPage], isEnd: true);
        case 'p2':
          return (data: <Object>[sunnyB], isEnd: true);
        case 'p3':
          throw StateError('p3 挂了');
      }
      return (data: const <Object>[], isEnd: true);
    }

    await pumpSearch(
      tester,
      plugins: plugins,
      selectedId: kAllSearchSourcesId,
      invoker: invoker,
    );
    expect(find.text('全部音源 · 3 个'), findsOneWidget);

    await submitQuery(tester, '晴天');

    // 三个音源都被请求了第 1 页。
    expect(calls.map((c) => '${c.pluginId}:${c.page}').toSet(), {
      'p1:1',
      'p2:1',
      'p3:1',
    });
    // 坏源不拖垮整体：结果来自正常音源，同时标出不可用来源。
    expect(find.text('不可用来源：坏源（p3 挂了）'), findsOneWidget);

    var tiles = tester.widgetList<TrackTile>(find.byType(TrackTile)).toList();
    expect(tiles, hasLength(2), reason: '晴天合并为一条，加上七里香共两条');
    expect(tiles.first.item.title, '晴天');
    expect(tiles.first.item.trackSources.map((s) => s.pluginId).toList(), [
      'p1',
      'p2',
    ]);
    expect(tiles.first.sourceLabels, ['酷狗源', 'QQ源']);
    expect(tiles.last.item.title, '七里香');

    // 加载更多：只请求还有下一页的 p1，且页码为 2。
    calls.clear();
    await tester.tap(find.text('加载更多'));
    await tester.pumpAndSettle();
    expect(calls.map((c) => '${c.pluginId}:${c.page}').toList(), ['p1:2']);

    tiles = tester.widgetList<TrackTile>(find.byType(TrackTile)).toList();
    expect(tiles, hasLength(3));
    expect(tiles.last.item.title, '夜曲');
    expect(find.text('加载更多'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('单插件模式：只查选中的音源，保持原有结果与分页行为', (tester) async {
    final plugins = [plugin('p1', '酷狗源'), plugin('p2', 'QQ源')];
    final calls = <({String pluginId, int page})>[];
    final sunnyA = track(title: '晴天', pluginId: 'p1', id: 'a1');
    final qiLiXiang = track(title: '七里香', pluginId: 'p1', id: 'a2');

    Future<({List<Object> data, bool isEnd})> invoker(
      PluginRecord plugin, {
      required String query,
      required int page,
      required String type,
    }) async {
      calls.add((pluginId: plugin.id, page: page));
      if (plugin.id != 'p1') return (data: const <Object>[], isEnd: true);
      return page == 1
          ? (data: <Object>[sunnyA, qiLiXiang], isEnd: false)
          : (data: const <Object>[], isEnd: true);
    }

    await pumpSearch(
      tester,
      plugins: plugins,
      selectedId: 'p1',
      invoker: invoker,
    );
    expect(find.text('全部音源 · 2 个'), findsNothing);
    expect(find.text('酷狗源'), findsOneWidget);

    await submitQuery(tester, '晴天');
    expect(calls.map((c) => '${c.pluginId}:${c.page}').toList(), ['p1:1']);

    final tiles = tester.widgetList<TrackTile>(find.byType(TrackTile)).toList();
    expect(tiles, hasLength(2));
    expect(tiles.every((t) => t.sourceLabels.isEmpty), isTrue);
    expect(find.textContaining('不可用来源'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('音源选择器：多插件时提供「全部音源」并可选中', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final plugins = [plugin('p1', '酷狗源'), plugin('p2', 'QQ源')];

    late WidgetRef capturedRef;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginListProvider.overrideWith((ref) async => plugins),
          settingsStoreProvider.overrideWithValue(store),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            bandOverride: WidthBand.xs,
            child: child ?? const SizedBox.shrink(),
          ),
          home: Scaffold(
            appBar: AppBar(
              leading: Consumer(
                builder: (context, ref, _) {
                  capturedRef = ref;
                  return const PluginPickerButton();
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('酷狗源'));
    await tester.pumpAndSettle();
    expect(find.text('全部音源'), findsOneWidget);

    await tester.tap(find.text('全部音源'));
    await tester.pumpAndSettle();
    expect(capturedRef.read(selectedSearchPluginProvider), kAllSearchSourcesId);
    expect(find.text('全部音源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
