import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/track_list_view.dart';
import '../domain/local_library.dart';
import 'collection_favorite_actions.dart';
import 'collection_favorite_button.dart';

/// 本地库合集（专辑 / 歌手 / 流派）的类型。
enum LocalCollectionKind {
  album('专辑'),
  artist('歌手'),
  genre('流派');

  const LocalCollectionKind(this.label);

  /// 界面展示用的中文标签。
  final String label;
}

/// 本地库合集详情页入参（路由 extra）。
class LocalCollectionArgs {
  const LocalCollectionArgs({
    required this.kind,
    required this.id,
    this.title = '',
    this.subtitle = '',
    this.coverUrl = '',
  });

  final LocalCollectionKind kind;
  final int id;

  /// 合集名称（列表页已拿到，直接带过来省一次查询）。
  final String title;

  /// 副标题（如「周杰伦 · 12 首」）。
  final String subtitle;

  /// 封面 URL，空串表示无封面。
  final String coverUrl;
}

/// 本地库专辑 / 歌手 / 流派的曲目列表页（二级页面）。
///
/// 只列本地来源的曲目；专辑与歌手按专辑内顺序（专辑 → 碟号 → 曲目号）排，
/// 流派按标题排。
class LocalCollectionScreen extends ConsumerWidget {
  const LocalCollectionScreen({super.key, required this.args});

  /// 由路由 extra 传入；缺失时按「内容不存在」处理。
  final LocalCollectionArgs? args;

  static const int _pageSize = 100;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final args = this.args;
    if (args == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('本地音乐')),
        body: const EmptyState(
          icon: Icons.library_music_rounded,
          title: '内容不存在',
          message: '该合集可能已不存在。',
        ),
      );
    }
    final title = args.title.isEmpty ? args.kind.label : args.title;
    final sort = args.kind == LocalCollectionKind.genre
        ? LocalTrackSort.title
        : LocalTrackSort.album;
    Future<List<Track>> load({required int? limit, required int offset}) async {
      final repo = await ref.read(trackLibraryRepositoryProvider.future);
      return repo.loadLocalTracks(
        albumId: args.kind == LocalCollectionKind.album ? args.id : null,
        artistId: args.kind == LocalCollectionKind.artist ? args.id : null,
        genreId: args.kind == LocalCollectionKind.genre ? args.id : null,
        sort: sort,
        limit: limit,
        offset: offset,
      );
    }

    final favorite = localCollectionFavorite(args);
    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          if (favorite != null) CollectionFavoriteButton(favorite: favorite),
        ],
      ),
      body: TrackListView(
        header: CollectionHeader(
          title: title,
          subtitle: args.subtitle,
          coverUrl: args.coverUrl,
        ),
        emptyHint: '这里还没有本地曲目',
        emptyMessage: '扫描本地目录或开启「边听边存」后，曲目会出现在这里。',
        loader: (page) async {
          // PagedController 的页码从 1 开始。
          final items = await load(
            limit: _pageSize,
            offset: (page - 1) * _pageSize,
          );
          return (data: items, isEnd: items.length < _pageSize);
        },
        playAllLoader: () => load(limit: null, offset: 0),
      ),
    );
  }
}
