import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/data/user_state_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/features/library/domain/local_library.dart';
import 'package:pomelo/features/library/domain/track_rating.dart';
import 'package:pomelo/features/library/presentation/local_library_providers.dart';
import 'package:pomelo/features/library/presentation/local_library_view.dart';
import 'package:pomelo/features/library/presentation/playlist_detail_screen.dart';
import 'package:pomelo/features/library/presentation/track_rating_actions.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/features/plugins/presentation/track_more.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:pomelo/shared/widgets/widgets.dart';
import 'package:toastification/toastification.dart';

/// 曲目评分：仓库读写（经 [UserStateRepository.setRating]）、评分弹层与
/// 本地库 / 歌单按评分排序。
void main() {
  late LibraryDatabase db;

  setUp(() {
    toastification.managers.clear();
    db = LibraryDatabase.memory();
  });

  tearDown(() async {
    TopToast.dismiss();
    await db.close();
  });

  Future<Track> savePluginTrack(String key) async {
    final saved = await TrackLibraryRepository(db).save(
      Track(
        title: '歌曲 $key',
        artists: const ['歌手'],
        trackSources: [
          TrackSource(id: key, pluginId: 'pm.demo', sourceKey: 'kw'),
        ],
      ),
    );
    return saved.track;
  }

  Future<Track> saveLocalTrack(String title) async {
    final saved = await TrackLibraryRepository(db).saveItem(
      LibraryItem(
        originKind: kOriginKindFile,
        title: title,
        artists: const ['歌手'],
        filePath: 'music/$title.mp3',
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

  List<String> visibleTitles(WidgetTester tester) => tester
      .widgetList<TrackTile>(find.byType(TrackTile))
      .map((t) => t.item.title)
      .toList();

  group('评分读写', () {
    test('TrackRatingActions 走 setRating 写入 / 清除并刷新评分读取', () async {
      final track = await savePluginTrack('a');
      final container = ProviderContainer(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);

      final actions = container.read(trackRatingActionsProvider);
      await actions.setRating(track, 4);
      expect((await UserStateRepository(db).get(track.id!))?.rating, 4);
      expect(await container.read(trackRatingProvider(track.id!).future), 4);
      expect(await container.read(trackRatingsProvider.future), {track.id!: 4});

      await actions.setRating(track, null);
      expect((await UserStateRepository(db).get(track.id!))?.rating, isNull);
      expect(
        await container.read(trackRatingProvider(track.id!).future),
        isNull,
      );
      expect(await container.read(trackRatingsProvider.future), isEmpty);
    });

    test('评分不触发本地库列表 reset（仅按评分排序时才刷新）', () async {
      final track = await savePluginTrack('r1');
      final container = ProviderContainer(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final actions = container.read(trackRatingActionsProvider);
      final before = container.read(localLibraryRevisionProvider);

      await actions.setRating(track, 3);
      expect(container.read(localLibraryRevisionProvider), before);

      container
          .read(localLibraryQueryProvider.notifier)
          .setSort(LocalTrackSort.rating);
      await actions.setRating(track, 5);
      expect(container.read(localLibraryRevisionProvider), before + 1);
    });

    test('未入库曲目评分：先入库再写入 rating，不重复建曲目行', () async {
      final container = ProviderContainer(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final unsaved = Track(
        title: '未入库歌曲',
        trackSources: const [
          TrackSource(id: 'u1', pluginId: 'pm.demo', sourceKey: 'kw'),
        ],
      );

      await container.read(trackRatingActionsProvider).setRating(unsaved, 5);
      final rows = await db.select(db.tracks).get();
      expect(rows, hasLength(1));
      expect((await UserStateRepository(db).get(rows.single.id))?.rating, 5);

      // 同一来源再评一次：仍只有一条曲目，评分更新。
      await container.read(trackRatingActionsProvider).setRating(unsaved, 2);
      expect(await db.select(db.tracks).get(), hasLength(1));
      expect((await UserStateRepository(db).get(rows.single.id))?.rating, 2);
    });
  });

  group('按评分排序（纯函数）', () {
    test('高分在前、未评分排最后、同分保持原顺序', () {
      const tracks = [
        Track(id: 1, title: '一'),
        Track(id: 2, title: '二'),
        Track(id: 3, title: '三'),
        Track(id: 4, title: '四'),
        Track(id: 5, title: '五'),
      ];
      final sorted = sortTracksByRating(tracks, {1: 3, 2: 5, 3: 3, 4: 4});
      expect(sorted.map((t) => t.id), [2, 4, 1, 3, 5]);
    });
  });

  group('评分 UI', () {
    testWidgets('本地库可切到按评分排序', (tester) async {
      final alpha = await saveLocalTrack('Alpha');
      final beta = await saveLocalTrack('Beta');
      final gamma = await saveLocalTrack('Gamma');
      expect(gamma.id, isNotNull);
      final state = UserStateRepository(db);
      await state.setRating(alpha.id!, 3);
      await state.setRating(beta.id!, 5);

      await pump(tester, const Scaffold(body: LocalLibraryView()));
      expect(visibleTitles(tester), ['Alpha', 'Beta', 'Gamma']);

      await tester.tap(find.byKey(const ValueKey('local-sort-rating')));
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), ['Beta', 'Alpha', 'Gamma']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('歌单详情可按评分排序，且不改变歌单内顺序', (tester) async {
      final playlistRepo = PlaylistRepository(db);
      final playlistId = await playlistRepo.create(name: '通勤');
      final a = await savePluginTrack('A');
      final b = await savePluginTrack('B');
      final c = await savePluginTrack('C');
      for (final track in [a, b, c]) {
        await playlistRepo.addTrack(playlistId, track.id!);
      }
      final state = UserStateRepository(db);
      await state.setRating(a.id!, 3);
      await state.setRating(b.id!, 5);

      await pump(tester, PlaylistDetailScreen(playlistId: playlistId));
      expect(visibleTitles(tester), ['歌曲 A', '歌曲 B', '歌曲 C']);
      expect(find.byIcon(Icons.drag_handle_rounded), findsNWidgets(3));

      await tester.tap(find.byKey(const ValueKey('playlist-sort-rating')));
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), ['歌曲 B', '歌曲 A', '歌曲 C']);
      expect(find.byIcon(Icons.drag_handle_rounded), findsNothing);
      expect(await playlistRepo.trackIds(playlistId), [a.id, b.id, c.id]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('曲目长按菜单打开评分弹层：显示当前评分，可评 4 星并清除', (tester) async {
      final track = await savePluginTrack('晴天');
      await pump(
        tester,
        Scaffold(
          body: Consumer(
            builder: (context, ref, _) => Center(
              child: ElevatedButton(
                onPressed: () => showTrackContextMenu(context, ref, track),
                child: const Text('打开菜单'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开菜单'));
      await tester.pumpAndSettle();
      expect(find.text('评分'), findsOneWidget);
      await tester.tap(find.text('评分'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('rating-star-4')), findsOneWidget);
      expect(find.text('未评分'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('rating-star-4')));
      await tester.pumpAndSettle();
      expect((await UserStateRepository(db).get(track.id!))?.rating, 4);
      TopToast.dismiss();
      await tester.pumpAndSettle();

      // 再次打开：弹层读回当前评分，可清除。
      await tester.tap(find.text('打开菜单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('评分'));
      await tester.pumpAndSettle();
      expect(find.text('4 星'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('rating-clear')));
      await tester.pumpAndSettle();
      expect((await UserStateRepository(db).get(track.id!))?.rating, isNull);
      TopToast.dismiss();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('评分弹层超出 1–5 范围不可产生（仅 5 颗星按钮）', (tester) async {
      final track = await savePluginTrack('七里香');
      await pump(
        tester,
        Scaffold(
          body: Consumer(
            builder: (context, ref, _) => Center(
              child: ElevatedButton(
                onPressed: () => showTrackContextMenu(context, ref, track),
                child: const Text('打开菜单'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开菜单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('评分'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('rating-star-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('rating-star-5')), findsOneWidget);
      expect(find.byKey(const ValueKey('rating-star-6')), findsNothing);
      TopToast.dismiss();
      await tester.pumpAndSettle();
    });
  });
}
