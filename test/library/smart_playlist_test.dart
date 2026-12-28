import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/data/user_state_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/features/library/domain/smart_playlist_rule.dart';
import 'package:pomelo/features/library/presentation/playlist_detail_screen.dart';
import 'package:pomelo/features/library/presentation/playlist_picker.dart';
import 'package:pomelo/features/library/presentation/playlist_providers.dart';
import 'package:pomelo/features/library/presentation/playlists_screen.dart';
import 'package:pomelo/features/library/presentation/smart_playlist_editor_screen.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:pomelo/shared/widgets/widgets.dart';
import 'package:toastification/toastification.dart';

/// 智能歌单：规则模型、本地库 AND 求值、Provider 动态刷新与编辑器 UI。
void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository library;
  late UserStateRepository userState;

  setUp(() {
    toastification.managers.clear();
    db = LibraryDatabase.memory();
    library = TrackLibraryRepository(db);
    userState = UserStateRepository(db);
  });

  tearDown(() async {
    TopToast.dismiss();
    await db.close();
  });

  Future<Track> saveLocal({
    required String title,
    List<String> artists = const ['周杰伦'],
    List<String> genres = const [],
    String? album,
    Duration? duration,
  }) async {
    final saved = await library.saveItem(
      LibraryItem(
        originKind: kOriginKindFile,
        title: title,
        artists: artists,
        album: album,
        genres: genres,
        duration: duration,
        filePath: 'music/$title.mp3',
      ),
    );
    return saved.track;
  }

  Future<Track> savePlugin(String title) async {
    final saved = await library.save(
      Track(
        title: title,
        artists: const ['周杰伦'],
        album: '在线专辑',
        genre: 'Pop',
        trackSources: const [
          TrackSource(id: 'p1', pluginId: 'pm.kugou', sourceKey: 'kg'),
        ],
      ),
    );
    return saved.track;
  }

  Future<void> pump(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            bandOverride: WidthBand.xs,
            child: TopToastHost(child: child ?? const SizedBox.shrink()),
          ),
          home: home,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('SmartPlaylistRule 模型', () {
    test('JSON 往返：启用字段才写出，空串 / 非法值归一为不限', () {
      const rule = SmartPlaylistRule(
        genre: 'Pop',
        artist: '周杰伦',
        loved: true,
        minPlayCount: 3,
        playedWithinDays: 30,
        minDurationMs: 180000,
        maxDurationMs: 300000,
      );
      final encoded = rule.encode();
      final decoded = SmartPlaylistRule.decode(encoded);
      expect(decoded, rule);
      expect(decoded!.summary, contains('流派：Pop'));
      expect(decoded.summary, contains('歌手：周杰伦'));
      expect(decoded.summary, contains('已收藏'));
      expect(decoded.summary, contains('播放≥3次'));
      expect(decoded.summary, contains('近30天播放过'));
      expect(decoded.summary, contains('时长 3–5 分钟'));
      expect(decoded.minDurationMinutes, 3);
      expect(decoded.maxDurationMinutes, 5);

      final sparse = SmartPlaylistRule.decode(
        '{"genre":"","minPlayCount":0,"playedWithinDays":-1,"unknown":1}',
      );
      expect(sparse, isNotNull);
      expect(sparse!.isEmpty, isTrue);
      expect(sparse.summary, '未设置条件');
    });

    test('空 / 损坏 JSON 返回 null；非 bool 的 loved 被忽略', () {
      expect(SmartPlaylistRule.decode(null), isNull);
      expect(SmartPlaylistRule.decode('  '), isNull);
      expect(SmartPlaylistRule.decode('{bad'), isNull);
      expect(SmartPlaylistRule.decode('[]'), isNull);
      final decoded = SmartPlaylistRule.decode('{"genre":"Pop","loved":"yes"}');
      expect(decoded!.loved, isNull);
      expect(decoded.genre, 'Pop');
    });
  });

  group('智能歌单求值', () {
    late DateTime now;
    late Track a;
    late Track b;
    late Track c;
    late Track e;

    setUp(() async {
      now = DateTime(2026, 12, 26, 12);
      final recent3d = now
          .subtract(const Duration(days: 3))
          .millisecondsSinceEpoch;
      final recent10d = now
          .subtract(const Duration(days: 10))
          .millisecondsSinceEpoch;
      final old40d = now
          .subtract(const Duration(days: 40))
          .millisecondsSinceEpoch;

      a = await saveLocal(
        title: '晴天',
        artists: const ['周杰伦'],
        genres: const ['Pop'],
        album: '叶惠美',
        duration: const Duration(minutes: 4, seconds: 29),
      );
      b = await saveLocal(
        title: '稻香',
        artists: const ['周杰伦'],
        genres: const ['Pop'],
        album: '魔杰座',
        duration: const Duration(minutes: 3, seconds: 40),
      );
      c = await saveLocal(
        title: '夜曲',
        artists: const ['周杰伦', '某人'],
        genres: const ['Rock'],
        album: '十一月的萧邦',
        duration: const Duration(minutes: 3, seconds: 30),
      );
      e = await saveLocal(
        title: '未知时长',
        artists: const ['其他歌手'],
        genres: const ['Pop'],
      );
      await savePlugin('在线晴天');

      final aId = a.id!;
      await userState.setLoved(aId, true);
      for (var i = 0; i < 3; i++) {
        await userState.touchPlayed(aId, recent3d);
      }
      final bId = b.id!;
      await userState.touchPlayed(bId, old40d);
      final cId = c.id!;
      await userState.setLoved(cId, true);
      for (var i = 0; i < 2; i++) {
        await userState.touchPlayed(cId, recent10d);
      }
    });

    Future<List<String>> titles(SmartPlaylistRule rule) async {
      final tracks = await library.loadSmartPlaylistTracks(rule, now: now);
      return [for (final t in tracks) t.title];
    }

    test('空规则不匹配任何曲目；求值覆盖媒体库内全部来源的已入库曲目', () async {
      expect(
        await library.loadSmartPlaylistTracks(const SmartPlaylistRule()),
        isEmpty,
      );
      final pop = await titles(const SmartPlaylistRule(genre: 'Pop'));
      expect(pop, unorderedEquals(['晴天', '稻香', '未知时长', '在线晴天']));
    });

    test('多条件 AND 组合同时满足才命中', () async {
      final result = await titles(
        const SmartPlaylistRule(
          genre: 'Pop',
          artist: '周杰伦',
          loved: true,
          minPlayCount: 2,
          playedWithinDays: 7,
          minDurationMs: 4 * 60000,
        ),
      );
      expect(result, ['晴天']);

      // 歌手条件命中所有该主歌手的已入库曲目（含合唱歌手与插件来源）。
      expect(
        await titles(const SmartPlaylistRule(artist: '周杰伦')),
        unorderedEquals(['晴天', '稻香', '夜曲', '在线晴天']),
      );
    });

    test('流派 / 收藏 / 未收藏条件', () async {
      // 流派名忽略大小写。
      expect(
        await titles(const SmartPlaylistRule(genre: 'pop')),
        unorderedEquals(['晴天', '稻香', '未知时长', '在线晴天']),
      );
      expect(await titles(const SmartPlaylistRule(genre: 'Rock')), ['夜曲']);
      expect(
        await titles(const SmartPlaylistRule(loved: true)),
        unorderedEquals(['晴天', '夜曲']),
      );
      // 未收藏含没有 user_state 行的曲目（含插件来源）。
      expect(
        await titles(const SmartPlaylistRule(loved: false)),
        unorderedEquals(['稻香', '未知时长', '在线晴天']),
      );
    });

    test('播放次数与最近播放条件', () async {
      expect(
        await titles(const SmartPlaylistRule(minPlayCount: 2)),
        unorderedEquals(['晴天', '夜曲']),
      );
      // 10 天前正好落在边界上（>= now - 10 天）。
      expect(
        await titles(const SmartPlaylistRule(playedWithinDays: 10)),
        unorderedEquals(['晴天', '夜曲']),
      );
      expect(await titles(const SmartPlaylistRule(playedWithinDays: 7)), [
        '晴天',
      ]);
    });

    test('时长下限 / 上限：未知时长不满足范围条件', () async {
      expect(await titles(const SmartPlaylistRule(minDurationMs: 4 * 60000)), [
        '晴天',
      ]);
      expect(
        await titles(const SmartPlaylistRule(maxDurationMs: 4 * 60000)),
        unorderedEquals(['稻香', '夜曲']),
      );
      expect(
        await titles(
          const SmartPlaylistRule(
            minDurationMs: 3 * 60000 + 30000,
            maxDurationMs: 4 * 60000,
          ),
        ),
        unorderedEquals(['稻香', '夜曲']),
      );
      // 无 duration 条件的「流派」仍能命中未知时长曲目。
      final ids = (await library.loadSmartPlaylistTracks(
        const SmartPlaylistRule(genre: 'Pop'),
        now: now,
      )).map((t) => t.id).toList();
      expect(ids, contains(e.id));
    });
  });

  group('Provider 动态求值', () {
    test('智能歌单 tracks 与计数随规则更新刷新；静态歌单仍读 playlist_items', () async {
      await saveLocal(
        title: '晴天',
        artists: const ['周杰伦'],
        genres: const ['Pop'],
        duration: const Duration(minutes: 4),
      );
      await saveLocal(
        title: '夜曲',
        artists: const ['周杰伦'],
        genres: const ['Rock'],
        duration: const Duration(minutes: 3),
      );
      final repo = PlaylistRepository(db);
      final smartId = await repo.create(
        name: '流行',
        kind: 'smart',
        rulesJson: const SmartPlaylistRule(genre: 'Pop').encode(),
      );
      final staticId = await repo.create(name: '手选');
      await repo.addTrack(
        staticId,
        (await library.loadLocalTracks()).first.id!,
      );

      final container = ProviderContainer(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      await container.read(playlistsProvider.future);

      Future<List<String>> smartTitles() async => [
        for (final t in await container.read(
          playlistTracksProvider(smartId).future,
        ))
          t.title,
      ];
      expect(await smartTitles(), ['晴天']);
      expect(await container.read(playlistTrackCountsProvider.future), {
        smartId: 1,
        staticId: 1,
      });
      expect([
        for (final t in await container.read(
          playlistTracksProvider(staticId).future,
        ))
          t.title,
      ], hasLength(1));

      await container
          .read(playlistsProvider.notifier)
          .updateRule(smartId, const SmartPlaylistRule(genre: 'Rock'));
      expect(await smartTitles(), ['夜曲']);
      expect(await container.read(playlistTrackCountsProvider.future), {
        smartId: 1,
        staticId: 1,
      });
      expect((await repo.list()).first.name, '流行');
    });

    testWidgets('歌曲加入歌单的选择列表不包含智能歌单', (tester) async {
      final repo = PlaylistRepository(db);
      await repo.create(name: '普通歌单');
      final smartId = await repo.create(
        name: '智能歌单',
        kind: 'smart',
        rulesJson: const SmartPlaylistRule(genre: 'Pop').encode(),
      );
      expect((await repo.list()).map((p) => p.id), contains(smartId));

      await pump(
        tester,
        Scaffold(
          body: Consumer(
            builder: (context, ref, _) => Center(
              child: ElevatedButton(
                onPressed: () => showAddToPlaylistSheet(
                  context,
                  ref,
                  const Track(
                    title: '歌',
                    trackSources: [
                      TrackSource(id: 'x', pluginId: 'p', sourceKey: 'kw'),
                    ],
                  ),
                ),
                child: const Text('加入歌单'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('加入歌单'));
      await tester.pumpAndSettle();
      expect(find.text('普通歌单'), findsOneWidget);
      expect(find.text('智能歌单'), findsNothing);
      expect(find.text('新建歌单…'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('智能歌单 UI', () {
    testWidgets('歌单列表展示智能歌单标记与动态曲目数', (tester) async {
      await saveLocal(
        title: '晴天',
        artists: const ['周杰伦'],
        genres: const ['Pop'],
        duration: const Duration(minutes: 4),
      );
      await saveLocal(
        title: '夜曲',
        artists: const ['周杰伦'],
        genres: const ['Rock'],
        duration: const Duration(minutes: 3),
      );
      final repo = PlaylistRepository(db);
      await repo.create(
        name: '流行精选',
        kind: 'smart',
        rulesJson: const SmartPlaylistRule(genre: 'Pop').encode(),
      );
      await repo.create(name: '手选');

      await pump(tester, const Scaffold(body: PlaylistsView()));
      expect(
        find.byKey(const ValueKey('new-smart-playlist-button')),
        findsOneWidget,
      );
      expect(find.text('流行精选'), findsOneWidget);
      expect(find.text('智能歌单 · 1 首'), findsOneWidget);
      expect(find.text('0 首'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('智能歌单详情：按规则展示曲目且不提供移除 / 拖动', (tester) async {
      await saveLocal(
        title: '晴天',
        artists: const ['周杰伦'],
        genres: const ['Pop'],
        duration: const Duration(minutes: 4),
      );
      await saveLocal(
        title: '夜曲',
        artists: const ['周杰伦'],
        genres: const ['Rock'],
        duration: const Duration(minutes: 3),
      );
      final id = await PlaylistRepository(db).create(
        name: '流派智能',
        kind: 'smart',
        rulesJson: const SmartPlaylistRule(genre: 'Pop').encode(),
      );

      await pump(tester, PlaylistDetailScreen(playlistId: id));
      expect(find.text('智能歌单 · 共 1 首'), findsOneWidget);
      expect(find.text('规则：流派：Pop'), findsOneWidget);
      final titles = tester
          .widgetList<TrackTile>(find.byType(TrackTile))
          .map((t) => t.item.title)
          .toList();
      expect(titles, ['晴天']);
      expect(find.byTooltip('从歌单移除'), findsNothing);
      expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
      expect(find.byKey(const ValueKey('playlist-sort-manual')), findsNothing);

      await tester.tap(find.byTooltip('更多'));
      await tester.pumpAndSettle();
      expect(find.text('编辑规则'), findsOneWidget);
      expect(find.text('清空曲目'), findsNothing);
      expect(find.text('删除歌单'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空规则 / 无匹配详情给出编辑规则入口', (tester) async {
      final id = await PlaylistRepository(db).create(
        name: '空智能',
        kind: 'smart',
        rulesJson: const SmartPlaylistRule(genre: 'NoSuchGenre').encode(),
      );
      await pump(tester, PlaylistDetailScreen(playlistId: id));
      expect(find.text('没有符合条件的曲目'), findsOneWidget);
      expect(find.text('编辑规则'), findsOneWidget);
      expect(find.text('智能歌单 · 共 0 首'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('规则编辑器：名称必填、至少一个条件，保存后写入智能歌单', (tester) async {
      await pump(
        tester,
        const SmartPlaylistEditorScreen(
          args: SmartPlaylistEditorArgs(rule: SmartPlaylistRule()),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('smart-playlist-save')));
      await tester.pumpAndSettle();
      expect(find.text('请输入歌单名称'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('smart-playlist-name')),
        '夜跑',
      );
      await tester.tap(find.byKey(const ValueKey('smart-playlist-save')));
      await tester.pumpAndSettle();
      expect(find.text('至少设置一个筛选条件'), findsOneWidget);
      expect(await PlaylistRepository(db).list(), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('规则编辑器：回显并保存全部条件为 rules_json', (tester) async {
      const rule = SmartPlaylistRule(
        genre: 'Pop',
        artist: '周杰伦',
        loved: true,
        minPlayCount: 2,
        playedWithinDays: 30,
        minDurationMs: 180000,
        maxDurationMs: 300000,
      );
      await pump(
        tester,
        const SmartPlaylistEditorScreen(
          args: SmartPlaylistEditorArgs(name: '夜跑', rule: rule),
        ),
      );
      expect(find.text('≥ 2 次'), findsOneWidget);
      expect(find.text('≥ 3 分钟'), findsOneWidget);
      expect(find.text('≤ 5 分钟'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('smart-playlist-save')));
      await tester.pumpAndSettle();
      final rows = await PlaylistRepository(db).list();
      expect(rows.single.name, '夜跑');
      expect(rows.single.kind, 'smart');
      expect(SmartPlaylistRule.decode(rows.single.rulesJson), rule);
      TopToast.dismiss();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
