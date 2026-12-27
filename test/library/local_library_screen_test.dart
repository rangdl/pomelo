import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/features/library/domain/library_task_result.dart';
import 'package:pomelo/features/library/domain/local_library.dart';
import 'package:pomelo/features/library/presentation/library_task_providers.dart';
import 'package:pomelo/features/library/presentation/library_task_result_screen.dart';
import 'package:pomelo/features/library/presentation/local_collection_screen.dart';
import 'package:pomelo/features/library/presentation/local_library_providers.dart';
import 'package:pomelo/features/library/presentation/local_library_view.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/features/plugins/presentation/library_screen.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:pomelo/shared/widgets/widgets.dart';
import 'package:toastification/toastification.dart';

/// 本地音乐库浏览：四视图 / 搜索 / 排序 / 合集详情 / 任务结果页。
void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
    toastification.managers.clear();
  });

  tearDown(() async {
    TopToast.dismiss();
    await db.close();
  });

  Future<Track> saveLocal({
    required String title,
    List<String> artists = const ['周杰伦'],
    String? album,
    List<String> genres = const [],
    int? trackNo,
  }) async {
    final saved = await repo.saveItem(
      LibraryItem(
        originKind: kOriginKindFile,
        title: title,
        artists: artists,
        album: album,
        genres: genres,
        trackNo: trackNo,
        filePath: 'music/$title.mp3',
      ),
    );
    return saved.track;
  }

  Future<Track> savePlugin(String title) async {
    final saved = await repo.save(
      Track(
        title: title,
        artists: const ['在线歌手'],
        album: '在线专辑',
        trackSources: const [
          TrackSource(id: 'x', pluginId: 'pm.kugou', sourceKey: 'kg'),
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

  List<String> visibleTitles(WidgetTester tester) => tester
      .widgetList<TrackTile>(find.byType(TrackTile))
      .map((t) => t.item.title)
      .toList();

  group('本地音乐库浏览', () {
    testWidgets('空库给出引导文案，不出现插件在线曲目', (tester) async {
      await savePlugin('在线歌曲');
      await pump(tester, const Scaffold(body: LocalLibraryView()));

      expect(find.text('本地音乐库还是空的'), findsOneWidget);
      expect(find.text('在线歌曲'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('曲目视图列出本地曲目，搜索按标题 / 歌手 / 专辑过滤', (tester) async {
      await saveLocal(title: '晴天', artists: ['周杰伦'], album: '叶惠美');
      await saveLocal(title: 'Blue Bird', artists: ['生物股长'], album: 'Blue');
      await pump(tester, const Scaffold(body: LocalLibraryView()));

      expect(visibleTitles(tester), ['Blue Bird', '晴天']);

      // 按专辑名过滤。
      await tester.enterText(find.byType(TextField), '叶惠美');
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), ['晴天']);

      // 按歌手名过滤（不区分英文大小写）。
      await tester.enterText(find.byType(TextField), 'blue');
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), ['Blue Bird']);

      // 没命中：空态 + 清空关键词按钮。
      await tester.enterText(find.byType(TextField), '不存在');
      await tester.pumpAndSettle();
      expect(find.text('没有找到匹配的本地曲目'), findsOneWidget);

      await tester.tap(find.byTooltip('清除'));
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), hasLength(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('排序：切到「加入时间」后后入库的排前面', (tester) async {
      await saveLocal(title: 'A 歌', artists: ['同一歌手'], album: '同一专辑');
      await saveLocal(title: 'B 歌', artists: ['同一歌手'], album: '同一专辑');
      await pump(tester, const Scaffold(body: LocalLibraryView()));

      // 默认按标题。
      expect(visibleTitles(tester), ['A 歌', 'B 歌']);

      await tester.tap(find.byKey(const ValueKey('local-sort-addedAt')));
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), ['B 歌', 'A 歌']);

      await tester.tap(find.byKey(const ValueKey('local-sort-artist')));
      await tester.pumpAndSettle();
      expect(visibleTitles(tester), hasLength(2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('专辑 / 歌手 / 流派三个视图各自列出本地库内容', (tester) async {
      await saveLocal(
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
        genres: ['Pop'],
      );
      await savePlugin('在线歌曲');
      await pump(tester, const Scaffold(body: LocalLibraryView()));

      await tester.tap(find.byKey(const ValueKey('local-section-albums')));
      await tester.pumpAndSettle();
      expect(find.text('叶惠美'), findsOneWidget);
      expect(find.text('周杰伦 · 1 首'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('local-section-artists')));
      await tester.pumpAndSettle();
      expect(find.text('周杰伦'), findsOneWidget);
      expect(find.text('1 首'), findsOneWidget);
      expect(find.text('在线歌手'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('local-section-genres')));
      await tester.pumpAndSettle();
      expect(find.text('Pop'), findsOneWidget);
      expect(find.text('1 首'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('最近一次任务结果显示为入口条', (tester) async {
      await saveLocal(title: '晴天', album: '叶惠美');
      await pump(tester, const Scaffold(body: LocalLibraryView()));

      final container = ProviderScope.containerOf(
        tester.element(find.byType(LocalLibraryView)),
      );
      container
          .read(libraryTaskResultsProvider.notifier)
          .recordScan(
            LibraryTaskResult(
              kind: LibraryTaskKind.scan,
              key: 'scan:1',
              title: '扫描「本地音乐」',
              successCount: 3,
              skippedCount: 2,
              failures: const [
                LibraryTaskFailure(path: 'bad.mp3', message: '读取标签失败'),
              ],
              finishedAt: DateTime(2026, 12, 26, 13, 30).millisecondsSinceEpoch,
            ),
          );
      await tester.pumpAndSettle();

      expect(find.text('上次扫描结果'), findsOneWidget);
      expect(find.text('成功 3 首 · 跳过 2 个 · 失败 1 个'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('本地合集详情页', () {
    testWidgets('专辑详情列出该专辑的本地曲目', (tester) async {
      final a = await saveLocal(
        title: '晴天',
        artists: ['周杰伦'],
        album: '叶惠美',
        trackNo: 1,
      );
      await saveLocal(
        title: '以父之名',
        artists: ['周杰伦'],
        album: '叶惠美',
        trackNo: 2,
      );
      await saveLocal(title: '稻香', artists: ['周杰伦'], album: '魔杰座');

      await pump(
        tester,
        LocalCollectionScreen(
          args: LocalCollectionArgs(
            kind: LocalCollectionKind.album,
            id: a.albumId!,
            title: '叶惠美',
            subtitle: '周杰伦 · 2 首',
          ),
        ),
      );

      expect(find.text('播放全部'), findsOneWidget);
      expect(visibleTitles(tester), ['晴天', '以父之名']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('歌手详情列出该歌手的本地曲目', (tester) async {
      final a = await saveLocal(title: '晴天', artists: ['周杰伦'], album: '叶惠美');
      await saveLocal(title: '稻香', artists: ['周杰伦'], album: '魔杰座');
      final artistId =
          (await db
                  .customSelect(
                    "SELECT ta.artist_id AS id FROM track_artists ta WHERE ta.track_id = ${a.id} LIMIT 1",
                  )
                  .get())
              .first
              .read<int>('id');

      await pump(
        tester,
        LocalCollectionScreen(
          args: LocalCollectionArgs(
            kind: LocalCollectionKind.artist,
            id: artistId,
            title: '周杰伦',
            subtitle: '2 首',
          ),
        ),
      );

      expect(visibleTitles(tester), ['晴天', '稻香']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('缺少入参时给出空态', (tester) async {
      await pump(tester, const LocalCollectionScreen(args: null));
      expect(find.text('内容不存在'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('任务结果页', () {
    testWidgets('展示成功数 / 跳过数与失败文件列表', (tester) async {
      await pump(
        tester,
        LibraryTaskResultScreen(
          result: LibraryTaskResult(
            kind: LibraryTaskKind.scan,
            key: 'scan:1',
            title: '扫描「本地音乐」',
            successCount: 12,
            skippedCount: 3,
            failures: const [
              LibraryTaskFailure(path: 'a/broken.flac', message: '读取标签失败'),
              LibraryTaskFailure(path: '', message: '列目录失败：权限不足'),
            ],
            finishedAt: DateTime(2026, 12, 26, 13, 30).millisecondsSinceEpoch,
          ),
        ),
      );

      expect(find.text('扫描「本地音乐」'), findsOneWidget);
      expect(find.text('成功 12 首 · 跳过 3 个 · 失败 2 个'), findsOneWidget);
      expect(find.text('扫描完成于 2026-12-26 13:30'), findsOneWidget);
      expect(find.text('a/broken.flac'), findsOneWidget);
      expect(find.text('读取标签失败'), findsOneWidget);
      expect(find.text('未定位到具体文件'), findsOneWidget);
      expect(find.text('列目录失败：权限不足'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有失败文件时给出成功提示', (tester) async {
      await pump(
        tester,
        const LibraryTaskResultScreen(
          result: LibraryTaskResult(
            kind: LibraryTaskKind.archive,
            key: kArchiveTaskKey,
            title: '边听边存归档',
            successCount: 1,
          ),
        ),
      );

      expect(find.text('成功 1 首'), findsOneWidget);
      expect(find.text('没有失败文件'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('未指定单条结果时展示本次会话的全部结果', (tester) async {
      await pump(tester, const LibraryTaskResultScreen());
      expect(find.text('还没有任务结果'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(LibraryTaskResultScreen)),
      );
      container
          .read(libraryTaskResultsProvider.notifier)
          .recordArchive(
            const ArchiveTaskEvent(title: '晴天', path: '/archive/晴天.mp3'),
          );
      container
          .read(libraryTaskResultsProvider.notifier)
          .recordArchive(
            const ArchiveTaskEvent(
              title: '稻香',
              path: '/cache/bad.audio',
              error: '不是可识别的音频',
            ),
          );
      await tester.pumpAndSettle();

      expect(find.text('边听边存归档'), findsOneWidget);
      expect(find.text('成功 1 首 · 失败 1 个'), findsOneWidget);
      expect(find.text('/cache/bad.audio'), findsOneWidget);
      expect(find.text('稻香：不是可识别的音频'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('任务结果状态', () {
    test('同一文件源重扫覆盖旧结果；归档结果累加成功数', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(libraryTaskResultsProvider.notifier);

      notifier.recordScan(
        const LibraryTaskResult(
          kind: LibraryTaskKind.scan,
          key: 'scan:1',
          title: '扫描「A」',
          successCount: 1,
        ),
      );
      notifier.recordScan(
        const LibraryTaskResult(
          kind: LibraryTaskKind.scan,
          key: 'scan:1',
          title: '扫描「A」',
          successCount: 5,
        ),
      );
      expect(container.read(libraryTaskResultsProvider), hasLength(1));
      expect(container.read(libraryTaskResultsProvider).single.successCount, 5);

      notifier.recordArchive(
        const ArchiveTaskEvent(title: '晴天', path: '/archive/晴天.mp3'),
      );
      notifier.recordArchive(
        const ArchiveTaskEvent(title: '晴天', path: '/archive/晴天.mp3'),
      );
      notifier.recordArchive(
        const ArchiveTaskEvent(title: '稻香', path: '/cache/bad', error: '坏了'),
      );
      final archive = container
          .read(libraryTaskResultsProvider)
          .firstWhere((r) => r.key == kArchiveTaskKey);
      expect(archive.successCount, 2);
      expect(archive.failures.single.path, '/cache/bad');
      expect(archive.failures.single.message, '稻香：坏了');
    });
  });

  group('「我的」页入口', () {
    testWidgets('「本地」Tab 展示本地音乐浏览', (tester) async {
      await saveLocal(title: '晴天', artists: ['周杰伦'], album: '叶惠美');
      await pump(tester, const Scaffold(body: LibraryScreen()));

      expect(find.text('本地'), findsOneWidget);
      await tester.tap(find.text('本地'));
      await tester.pumpAndSettle();

      expect(find.byType(LocalLibraryView), findsOneWidget);
      expect(find.text('晴天'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('LocalLibraryQuery', () {
    test('默认按标题排序，setSearch / setSort 更新状态', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(localLibraryQueryProvider.notifier);
      expect(container.read(localLibraryQueryProvider).sort.label, '标题');

      notifier.setSearch('晴天');
      notifier.setSort(LocalTrackSort.addedAt);
      final state = container.read(localLibraryQueryProvider);
      expect(state.search, '晴天');
      expect(state.sort.label, '加入时间');
    });
  });
}
