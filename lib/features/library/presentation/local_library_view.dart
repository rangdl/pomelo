import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/models/track.dart';
import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/track_list_view.dart';
import '../domain/library_task_result.dart';
import '../domain/local_library.dart';
import 'library_task_providers.dart';
import 'library_task_result_screen.dart' show taskResultSummary;
import 'local_collection_screen.dart';
import 'local_library_providers.dart';

/// 本地音乐库浏览：「曲目 / 专辑 / 歌手 / 流派」四个视图 + 本地搜索 + 排序。
///
/// 「我的」页的「本地」Tab 直接用这个组件；只展示带本地来源的已入库曲目
/// （文件源扫描 + 边听边存归档），不混插件在线内容。
class LocalLibraryView extends ConsumerStatefulWidget {
  const LocalLibraryView({super.key, this.hasNavigation = false});

  /// 一级页面（「我的」页 Tab）传 true：底部还要避开导航胶囊。
  final bool hasNavigation;

  @override
  ConsumerState<LocalLibraryView> createState() => _LocalLibraryViewState();
}

class _LocalLibraryViewState extends ConsumerState<LocalLibraryView> {
  static const int _pageSize = 100;

  final TextEditingController _search = TextEditingController();
  LocalLibrarySection _section = LocalLibrarySection.tracks;

  @override
  void initState() {
    super.initState();
    // 切到其它 Tab 再回来时 widget 会被重建，关键词存在 provider 里，
    // 这里回填到输入框，避免「列表已过滤但搜索框是空的」。
    _search.text = ref.read(localLibraryQueryProvider).search;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _search.clear();
    ref.read(localLibraryQueryProvider.notifier).setSearch('');
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final query = ref.watch(localLibraryQueryProvider);
    final results = ref.watch(libraryTaskResultsProvider);
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.xs,
            AppSpacing.page,
            0,
          ),
          child: TextField(
            controller: _search,
            decoration: InputDecoration(
              hintText: '搜索本地曲目 / 歌手 / 专辑',
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清除',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: _clearSearch,
                    ),
            ),
            textInputAction: TextInputAction.search,
            onChanged: (text) {
              setState(() {});
              ref
                  .read(localLibraryQueryProvider.notifier)
                  .setSearch(text.trim());
            },
          ),
        ),
        // 视图筛选：纯文字横排（规范 §5.3，禁止 ChoiceChip）。
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.xs,
            AppSpacing.page,
            0,
          ),
          child: Row(
            children: [
              for (final view in LocalLibrarySection.values)
                Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.lg),
                  child: TextFilterButton(
                    key: ValueKey('local-section-${view.name}'),
                    label: view.label,
                    selected: _section == view,
                    onTap: () => setState(() => _section = view),
                  ),
                ),
            ],
          ),
        ),
        // 排序只作用于曲目视图：专辑 / 歌手 / 流派按名称排。
        if (_section == LocalLibrarySection.tracks)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.page,
              0,
              AppSpacing.page,
              0,
            ),
            child: Row(
              children: [
                Text(
                  '排序',
                  style: TextStyle(
                    fontSize: AppText.compact,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final sort in LocalTrackSort.values)
                          Padding(
                            padding: const EdgeInsets.only(
                              right: AppSpacing.xs,
                            ),
                            child: TextFilterButton(
                              key: ValueKey('local-sort-${sort.name}'),
                              label: sort.label,
                              selected: query.sort == sort,
                              onTap: () => ref
                                  .read(localLibraryQueryProvider.notifier)
                                  .setSort(sort),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        Expanded(child: _body(query, results)),
      ],
    );
  }

  Widget _body(LocalLibraryQuery query, List<LibraryTaskResult> results) {
    final banner = results.isEmpty
        ? null
        : _TaskResultEntry(
            result: results.first,
            onTap: () => context.push('/library-task-result'),
          );
    return switch (_section) {
      LocalLibrarySection.tracks => _tracksView(query, banner),
      LocalLibrarySection.albums => _albumsView(query, banner),
      LocalLibrarySection.artists => _artistsView(query, banner),
      LocalLibrarySection.genres => _genresView(query, banner),
    };
  }

  // ---- 曲目 ----

  Widget _tracksView(LocalLibraryQuery query, Widget? banner) {
    final revision = ref.watch(localLibraryRevisionProvider);
    Future<List<Track>> load({required int? limit, required int offset}) async {
      final repo = await ref.read(trackLibraryRepositoryProvider.future);
      return repo.loadLocalTracks(
        query: query.search,
        sort: query.sort,
        limit: limit,
        offset: offset,
      );
    }

    final searching = query.search.isNotEmpty;
    return TrackListView(
      hasNavigation: widget.hasNavigation,
      // 搜索词 / 排序 / 刷新版本任一变化都从头重新加载。
      resetKey: '${query.search}|${query.sort.name}|$revision',
      header: banner,
      emptyHint: searching ? '没有找到匹配的本地曲目' : '本地音乐库还是空的',
      emptyMessage: searching
          ? '换个关键词，或到专辑 / 歌手 / 流派视图里看看。'
          : '到「设置 → 文件源」添加目录并扫描，或开启「边听边存」把听过的歌存入本地。',
      loader: (page) async {
        // PagedController 的页码从 1 开始。
        final items = await load(
          limit: _pageSize,
          offset: (page - 1) * _pageSize,
        );
        return (data: items, isEnd: items.length < _pageSize);
      },
      playAllLoader: () => load(limit: null, offset: 0),
    );
  }

  // ---- 专辑 ----

  Widget _albumsView(LocalLibraryQuery query, Widget? banner) {
    final async = ref.watch(localAlbumsProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => _errorState(
        '加载本地专辑失败',
        '$e',
        () => ref.invalidate(localAlbumsProvider),
      ),
      data: (albums) {
        if (albums.isEmpty) return _emptyState(query.search.isNotEmpty);
        return _gridPage(
          banner: banner,
          itemCount: albums.length,
          itemBuilder: (context, index) {
            final album = albums[index];
            final subtitle = [
              if (album.artist.isNotEmpty) album.artist,
              '${album.trackCount} 首',
            ].join(' · ');
            return PosterCard(
              title: album.title.isEmpty ? '未知专辑' : album.title,
              subtitle: subtitle,
              coverUrl: album.artwork.isEmpty ? null : album.artwork,
              onTap: () => context.push(
                '/local-album',
                extra: LocalCollectionArgs(
                  kind: LocalCollectionKind.album,
                  id: album.id,
                  title: album.title,
                  subtitle: subtitle,
                  coverUrl: album.artwork,
                ),
              ),
            );
          },
        );
      },
    );
  }

  // ---- 歌手 ----

  Widget _artistsView(LocalLibraryQuery query, Widget? banner) {
    final async = ref.watch(localArtistsProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => _errorState(
        '加载本地歌手失败',
        '$e',
        () => ref.invalidate(localArtistsProvider),
      ),
      data: (artists) {
        if (artists.isEmpty) return _emptyState(query.search.isNotEmpty);
        return _gridPage(
          banner: banner,
          itemCount: artists.length,
          itemBuilder: (context, index) {
            final artist = artists[index];
            return PosterCard(
              title: artist.name.isEmpty ? '未知歌手' : artist.name,
              subtitle: '${artist.trackCount} 首',
              coverUrl: artist.artwork.isEmpty ? null : artist.artwork,
              onTap: () => context.push(
                '/local-artist',
                extra: LocalCollectionArgs(
                  kind: LocalCollectionKind.artist,
                  id: artist.id,
                  title: artist.name,
                  subtitle: '${artist.trackCount} 首',
                  coverUrl: artist.artwork,
                ),
              ),
            );
          },
        );
      },
    );
  }

  // ---- 流派 ----

  Widget _genresView(LocalLibraryQuery query, Widget? banner) {
    final async = ref.watch(localGenresProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => _errorState(
        '加载本地流派失败',
        '$e',
        () => ref.invalidate(localGenresProvider),
      ),
      data: (genres) {
        if (genres.isEmpty) return _emptyState(query.search.isNotEmpty);
        final scheme = Theme.of(context).colorScheme;
        return ContentFrame(
          child: ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(
                context,
                ref,
                hasNavigation: widget.hasNavigation,
              ),
            ),
            children: [
              ?banner,
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentSettings,
                children: [
                  for (final genre in genres)
                    ListTile(
                      leading: Container(
                        width: AppIconBadge.size,
                        height: AppIconBadge.size,
                        decoration: BoxDecoration(
                          color: AppIconBadge.background(scheme),
                          borderRadius: AppRadius.badgeBorder,
                        ),
                        child: Icon(
                          Icons.category_rounded,
                          size: AppIconBadge.glyphSize,
                          color: AppIconBadge.foreground(scheme),
                        ),
                      ),
                      title: Text(
                        genre.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppText.rowTitle,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        '${genre.trackCount} 首',
                        style: TextStyle(
                          fontSize: AppText.rowSubtitle,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      trailing: Icon(
                        Icons.chevron_right_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                      onTap: () => context.push(
                        '/local-genre',
                        extra: LocalCollectionArgs(
                          kind: LocalCollectionKind.genre,
                          id: genre.id,
                          title: genre.name,
                          subtitle: '${genre.trackCount} 首',
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  // ---- 公共 ----

  /// 媒体网格页（专辑 / 歌手）：网格列数按宽度档走 `AdaptiveGrid`。
  Widget _gridPage({
    required Widget? banner,
    required int itemCount,
    required IndexedWidgetBuilder itemBuilder,
  }) {
    return ContentFrame(
      child: ListView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.sm,
          AppSpacing.page,
          pageBottomPadding(context, ref, hasNavigation: widget.hasNavigation),
        ),
        children: [
          ?banner,
          GridView.builder(
            shrinkWrap: true,
            // 外层已经承载整页滚动与底部留白，内层网格不再自己滚。
            physics: const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            gridDelegate: AdaptiveGrid.delegate(
              context,
              childAspectRatio: 0.72,
              spacing: AppSpacing.gridGap,
            ),
            itemCount: itemCount,
            itemBuilder: itemBuilder,
          ),
        ],
      ),
    );
  }

  Widget _emptyState(bool searching) {
    if (searching) {
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: '没有找到匹配的本地内容',
        message: '换个关键词，或清空搜索词。',
        actions: [
          FilledButton.tonalIcon(
            onPressed: _clearSearch,
            icon: const Icon(Icons.close_rounded),
            label: const Text('清空关键词'),
          ),
        ],
      );
    }
    return const EmptyState(
      icon: Icons.library_music_rounded,
      title: '本地音乐库还是空的',
      message: '到「设置 → 文件源」添加目录并扫描，或开启「边听边存」把听过的歌存入本地。',
    );
  }

  Widget _errorState(String title, String message, VoidCallback onRetry) {
    return EmptyState(
      icon: Icons.error_outline_rounded,
      title: title,
      message: message,
      actions: [
        FilledButton.tonalIcon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('重试'),
        ),
      ],
    );
  }
}

/// 最近一次后台任务（扫描 / 归档）结果的入口：点开进结果页。
class _TaskResultEntry extends StatelessWidget {
  const _TaskResultEntry({required this.result, required this.onTap});

  final LibraryTaskResult result;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: GroupCard(
        children: [
          ListTile(
            leading: Container(
              width: AppIconBadge.size,
              height: AppIconBadge.size,
              decoration: BoxDecoration(
                color: AppIconBadge.background(scheme),
                borderRadius: AppRadius.badgeBorder,
              ),
              child: Icon(
                result.hasFailures
                    ? Icons.error_outline_rounded
                    : Icons.task_alt_rounded,
                size: AppIconBadge.glyphSize,
                color: AppIconBadge.foreground(scheme),
              ),
            ),
            title: Text(
              '上次${result.kind.label}结果',
              style: const TextStyle(
                fontSize: AppText.rowTitle,
                fontWeight: FontWeight.w600,
              ),
            ),
            subtitle: Text(
              taskResultSummary(result),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: scheme.onSurfaceVariant,
              ),
            ),
            trailing: Icon(
              Icons.chevron_right_rounded,
              color: scheme.onSurfaceVariant,
            ),
            onTap: onTap,
          ),
        ],
      ),
    );
  }
}
