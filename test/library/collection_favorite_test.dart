import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/collection_favorite_repository.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/playlist_repository.dart';
import 'package:pomelo/features/library/domain/collection_favorite.dart';
import 'package:pomelo/features/library/presentation/collection_favorite_providers.dart';
import 'package:pomelo/features/library/presentation/local_collection_screen.dart';
import 'package:pomelo/features/library/presentation/playlist_detail_screen.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/features/plugins/presentation/library_screen.dart';
import 'package:pomelo/shared/models/media_item.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

/// 集合条目收藏（歌单 / 专辑 / 歌手）：独立模型、仓库、Provider、UI 与备份。
void main() {
  late LibraryDatabase db;
  late CollectionFavoriteRepository repo;

  setUp(() {
    toastification.managers.clear();
    db = LibraryDatabase.memory();
    repo = CollectionFavoriteRepository(db);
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

  group('收藏模型', () {
    test('本地条目：id 带类型与数字 id，ref 保存重开所需信息', () {
      final favorite = CollectionFavorite.local(
        kind: CollectionFavoriteKind.album,
        localId: 7,
        title: '叶惠美',
        cover: 'https://img/album.jpg',
        subtitle: '12 首',
        createdAt: 100,
      );

      expect(favorite.id, 'local:album:7');
      expect(favorite.kind, CollectionFavoriteKind.album);
      expect(favorite.title, '叶惠美');
      expect(favorite.cover, 'https://img/album.jpg');
      expect(favorite.createdAt, 100);
      expect(favorite.isPlugin, isFalse);
      expect(favorite.localId, 7);
      expect(favorite.subtitle, '12 首');
    });

    test('插件条目：id 带插件 id 与类型，保留原始引用供再次打开', () {
      final item = ArtistItem(
        id: 'a-1',
        title: '周杰伦',
        artwork: 'https://img/artist.jpg',
        description: '华语歌手',
        pluginId: 'pm.kugou',
        raw: const {'id': 'a-1', 'platform': 'kg', 'extra': 1},
      );
      final favorite = CollectionFavorite.fromMediaItem(
        kind: CollectionFavoriteKind.artist,
        item: item,
        createdAt: 200,
      );

      expect(favorite.id, 'plugin:pm.kugou:artist:a-1');
      expect(favorite.kind, CollectionFavoriteKind.artist);
      expect(favorite.title, '周杰伦');
      expect(favorite.cover, 'https://img/artist.jpg');
      expect(favorite.isPlugin, isTrue);
      expect(favorite.pluginId, 'pm.kugou');
      expect(favorite.itemId, 'a-1');
      expect(favorite.description, '华语歌手');
      expect(favorite.pluginRaw['platform'], 'kg');
    });
  });

  group('收藏仓库', () {
    test('toggle 切换收藏、list 最新在前，字段与引用原样回读', () async {
      final first = CollectionFavorite.local(
        kind: CollectionFavoriteKind.playlist,
        localId: 1,
        title: '通勤',
        subtitle: '本地歌单',
        createdAt: 100,
      );
      final second = CollectionFavorite.fromMediaItem(
        kind: CollectionFavoriteKind.album,
        item: const AlbumItem(
          id: 'al-1',
          title: '叶惠美',
          artwork: 'https://img/a.jpg',
          pluginId: 'pm.kugou',
          raw: {'id': 'al-1', 'platform': 'kg'},
        ),
        createdAt: 200,
      );

      expect(await repo.contains(first.id), isFalse);
      expect(await repo.toggle(first), isTrue);
      expect(await repo.toggle(second), isTrue);
      expect(await repo.contains(first.id), isTrue);

      final list = await repo.list();
      expect(list.map((f) => f.id), [second.id, first.id]);
      expect(list.last.title, '通勤');
      expect(list.last.subtitle, '本地歌单');
      expect(list.first.cover, 'https://img/a.jpg');
      expect(list.first.pluginRaw['platform'], 'kg');

      // 再次 toggle 同一 id：取消收藏。
      expect(await repo.toggle(first), isFalse);
      expect(await repo.contains(first.id), isFalse);
      expect((await repo.list()).map((f) => f.id), [second.id]);
    });

    test('save 覆盖同 id 的最新标题与封面；remove / clearKind / clear 生效', () async {
      final favorite = CollectionFavorite.local(
        kind: CollectionFavoriteKind.album,
        localId: 2,
        title: '旧标题',
        cover: 'old.jpg',
        createdAt: 10,
      );
      await repo.save(favorite);
      await repo.save(
        CollectionFavorite(
          id: favorite.id,
          kind: favorite.kind,
          title: '新标题',
          cover: 'new.jpg',
          ref: favorite.ref,
          createdAt: favorite.createdAt,
        ),
      );
      expect((await repo.list()).single.title, '新标题');
      expect((await repo.list()).single.cover, 'new.jpg');

      await repo.save(
        CollectionFavorite.local(
          kind: CollectionFavoriteKind.artist,
          localId: 3,
          title: '歌手',
          createdAt: 20,
        ),
      );
      await repo.clearKind(CollectionFavoriteKind.album);
      expect((await repo.list()).map((f) => f.kind), [
        CollectionFavoriteKind.artist,
      ]);

      await repo.remove('local:artist:3');
      expect(await repo.list(), isEmpty);

      await repo.save(favorite);
      await repo.clear();
      expect(await repo.list(), isEmpty);
    });

    test('损坏的 ref_json 与未知类型不会让列表崩：未知类型跳过、坏引用按空处理', () async {
      await db.customStatement(
        'INSERT INTO collection_favorites(id, kind, title, cover, ref_json, '
        "created_at) VALUES ('unknown:1', 'podcast', '播客', '', '{}', 1)",
      );
      await db.customStatement(
        'INSERT INTO collection_favorites(id, kind, title, cover, ref_json, '
        "created_at) VALUES ('local:album:9', 'album', '坏引用', '', '{bad', 2)",
      );

      final list = await repo.list();
      expect(list, hasLength(1));
      expect(list.single.id, 'local:album:9');
      expect(list.single.ref, isEmpty);
    });
  });

  group('收藏 Provider', () {
    test('toggle / remove / clearKind 同步更新状态', () async {
      final container = ProviderContainer(
        overrides: [libraryDatabaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      expect(await container.read(collectionFavoritesProvider.future), isEmpty);

      final album = CollectionFavorite.local(
        kind: CollectionFavoriteKind.album,
        localId: 5,
        title: '专辑',
        createdAt: 1,
      );
      final artist = CollectionFavorite.local(
        kind: CollectionFavoriteKind.artist,
        localId: 6,
        title: '歌手',
        createdAt: 2,
      );

      expect(
        await container
            .read(collectionFavoritesProvider.notifier)
            .toggle(album),
        isTrue,
      );
      expect(
        await container
            .read(collectionFavoritesProvider.notifier)
            .toggle(artist),
        isTrue,
      );
      expect(container.read(collectionFavoritesProvider).value, hasLength(2));

      await container
          .read(collectionFavoritesProvider.notifier)
          .clearKind(CollectionFavoriteKind.album);
      expect(
        container.read(collectionFavoritesProvider).value!.map((f) => f.id),
        [artist.id],
      );

      await container
          .read(collectionFavoritesProvider.notifier)
          .remove(artist.id);
      expect(container.read(collectionFavoritesProvider).value, isEmpty);
    });
  });

  group('收藏 UI', () {
    testWidgets('本地歌单详情可收藏：按钮状态与仓库同步，收藏出现在「我的」歌单子 Tab', (tester) async {
      final playlistId = await PlaylistRepository(db).create(name: '通勤');

      await pump(tester, PlaylistDetailScreen(playlistId: playlistId));
      expect(find.byTooltip('收藏歌单'), findsOneWidget);
      await tester.tap(find.byTooltip('收藏歌单'));
      await tester.pumpAndSettle();

      expect(find.byTooltip('取消收藏歌单'), findsOneWidget);
      final saved = await repo.list();
      expect(saved.single.id, 'local:playlist:$playlistId');
      expect(saved.single.title, '通勤');
      expect(tester.takeException(), isNull);

      // 「我的」收藏 Tab → 歌单子 Tab 展示已收藏歌单。
      await pump(tester, const Scaffold(body: LibraryScreen()));
      await tester.tap(find.byKey(const ValueKey('favorite-tab-playlists')));
      await tester.pumpAndSettle();
      expect(find.text('通勤'), findsWidgets);
      expect(find.text('歌单 · 本地歌单'), findsOneWidget);

      // 列表里取消收藏后回到空态。
      await tester.tap(find.byTooltip('取消收藏'));
      await tester.pumpAndSettle();
      expect(find.text('还没有收藏歌单'), findsOneWidget);
      expect(await repo.list(), isEmpty);
      TopToast.dismiss();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('本地专辑详情可收藏，收藏列表按子 Tab 分类展示', (tester) async {
      await pump(
        tester,
        const LocalCollectionScreen(
          args: LocalCollectionArgs(
            kind: LocalCollectionKind.album,
            id: 3,
            title: '叶惠美',
            subtitle: '0 首',
            coverUrl: 'https://img/album.jpg',
          ),
        ),
      );
      expect(find.byTooltip('收藏专辑'), findsOneWidget);
      await tester.tap(find.byTooltip('收藏专辑'));
      await tester.pumpAndSettle();

      final saved = await repo.list();
      expect(saved.single.id, 'local:album:3');
      expect(saved.single.kind, CollectionFavoriteKind.album);
      expect(saved.single.cover, 'https://img/album.jpg');
      expect(saved.single.subtitle, '0 首');
      expect(find.byTooltip('取消收藏专辑'), findsOneWidget);

      await pump(tester, const Scaffold(body: LibraryScreen()));
      await tester.tap(find.byKey(const ValueKey('favorite-tab-albums')));
      await tester.pumpAndSettle();
      expect(find.text('叶惠美'), findsOneWidget);
      expect(find.text('专辑 · 0 首'), findsOneWidget);

      // 切到歌手子 Tab 时不会混入专辑收藏。
      await tester.tap(find.byKey(const ValueKey('favorite-tab-artists')));
      await tester.pumpAndSettle();
      expect(find.text('叶惠美'), findsNothing);
      expect(find.text('还没有收藏歌手'), findsOneWidget);
      TopToast.dismiss();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('流派页不提供收藏按钮', (tester) async {
      await pump(
        tester,
        const LocalCollectionScreen(
          args: LocalCollectionArgs(
            kind: LocalCollectionKind.genre,
            id: 1,
            title: 'Pop',
          ),
        ),
      );
      expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  test('v7 → v8 迁移：旧库缺少 collection_favorites 时自动建表并可读写', () async {
    final dir = await Directory.systemTemp.createTemp('pomelo_v8_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final file = File(p.join(dir.path, 'library.sqlite'));

    final old = LibraryDatabase(NativeDatabase(file));
    await old.customStatement('DROP TABLE collection_favorites');
    await old.customStatement('PRAGMA user_version = 7');
    await old.close();

    final reopened = LibraryDatabase(NativeDatabase(file));
    addTearDown(reopened.close);
    final migratedRepo = CollectionFavoriteRepository(reopened);
    expect(await migratedRepo.list(), isEmpty);
    await migratedRepo.save(
      CollectionFavorite.local(
        kind: CollectionFavoriteKind.playlist,
        localId: 1,
        title: '迁移后收藏',
        createdAt: 1,
      ),
    );
    expect((await migratedRepo.list()).single.title, '迁移后收藏');
  });

  test('备份收藏 section 同步导出 / 恢复条目收藏', () async {
    final favorite = CollectionFavorite.local(
      kind: CollectionFavoriteKind.artist,
      localId: 8,
      title: '周杰伦',
      cover: 'https://img/artist.jpg',
      subtitle: '12 首',
      createdAt: 123,
    );
    await repo.save(favorite);
    final sections = LibraryBackupSections(db);

    final exported = await sections.exportFavorites();
    expect(exported.single['collectionId'], favorite.id);
    expect(exported.single['kind'], 'artist');

    await sections.clearSection('favorites');
    expect(await repo.list(), isEmpty);

    await sections.importFavorites(exported);
    final restored = await repo.list();
    expect(restored.single.id, favorite.id);
    expect(restored.single.title, '周杰伦');
    expect(restored.single.cover, 'https://img/artist.jpg');
    expect(restored.single.subtitle, '12 首');
    expect(restored.single.createdAt, 123);
  });
}
