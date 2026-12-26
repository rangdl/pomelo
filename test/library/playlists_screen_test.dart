import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/presentation/playlist_detail_screen.dart';
import 'package:pomelo/features/library/presentation/playlist_picker.dart';
import 'package:pomelo/features/library/presentation/playlists_screen.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

Track track(String id) => Track(
  title: '歌曲 $id',
  trackSources: [TrackSource(id: id, pluginId: 'p', sourceKey: 'kw')],
);

/// 歌单 UI：列表页新建、详情页展示 / 移除 / 重命名，以及「加入歌单」弹层。
void main() {
  late LibraryDatabase db;

  setUp(() {
    db = LibraryDatabase.memory();
    // toastification 是全局单例，不清掉会把提示插进上一个用例已销毁的 overlay。
    toastification.managers.clear();
  });

  tearDown(() async {
    TopToast.dismiss();
    await db.close();
  });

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

  testWidgets('歌单列表：空态 → 新建歌单 → 列表显示名称与曲目数', (tester) async {
    await pump(tester, const Scaffold(body: PlaylistsView()));
    expect(find.text('还没有歌单'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '新建歌单'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '通勤');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(find.text('通勤'), findsOneWidget);
    expect(find.text('0 首'), findsOneWidget);
    expect((await PlaylistRepository(db).list()).single.name, '通勤');
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建歌单：名称为空时提示，不创建', (tester) async {
    await pump(tester, const Scaffold(body: PlaylistsView()));

    await tester.tap(find.widgetWithText(FilledButton, '新建歌单'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(find.text('请输入歌单名称'), findsOneWidget);
    expect(await PlaylistRepository(db).list(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌单详情：展示曲目，移除后变空态', (tester) async {
    final repo = PlaylistRepository(db);
    final id = await repo.create(name: '通勤');
    final saved = await TrackLibraryRepository(db).save(track('A'));
    await repo.addTrack(id, saved.track.id!);

    await pump(tester, PlaylistDetailScreen(playlistId: id));
    expect(find.text('歌曲 A'), findsOneWidget);
    expect(find.text('共 1 首'), findsOneWidget);

    await tester.tap(find.byTooltip('从歌单移除'));
    await tester.pumpAndSettle();
    expect(find.text('歌单还是空的'), findsOneWidget);
    expect(await repo.trackIds(id), isEmpty);

    TopToast.dismiss();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌单详情：重命名后标题与列表同步更新', (tester) async {
    final repo = PlaylistRepository(db);
    final id = await repo.create(name: '旧名');

    await pump(tester, PlaylistDetailScreen(playlistId: id));
    expect(find.text('旧名'), findsNWidgets(2)); // AppBar + 头部标题

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新名');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('新名'), findsNWidgets(2));
    expect((await repo.list()).single.name, '新名');

    TopToast.dismiss();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('歌单详情：歌单不存在时给出空态', (tester) async {
    await pump(tester, const PlaylistDetailScreen(playlistId: 999));
    expect(find.text('歌单不存在'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('加入歌单：选「新建歌单…」创建并加入曲目', (tester) async {
    final repo = PlaylistRepository(db);
    await repo.create(name: '已有歌单');

    await pump(
      tester,
      Scaffold(
        body: Consumer(
          builder: (context, ref, _) => Center(
            child: ElevatedButton(
              onPressed: () => showAddToPlaylistSheet(context, ref, track('A')),
              child: const Text('加入歌单'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('加入歌单'));
    await tester.pumpAndSettle();
    expect(find.text('已有歌单'), findsOneWidget);
    expect(find.text('新建歌单…'), findsOneWidget);

    await tester.tap(find.text('新建歌单…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新歌单');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    final rows = await repo.list();
    expect(rows.map((r) => r.name), containsAll(['已有歌单', '新歌单']));
    final created = rows.firstWhere((r) => r.name == '新歌单');
    expect(await repo.trackIds(created.id), hasLength(1));

    TopToast.dismiss();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
