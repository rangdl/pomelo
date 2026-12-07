import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../plugins/application/plugin_content_service.dart';
import '../../playback/presentation/player_sheet.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/presentation/discover_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/presentation/toplists_providers.dart';
import '../../plugins/runtime/plugin_worker.dart';
import 'cover_grid.dart';
import 'recommend_browse_screen.dart';

// ---------------------------------------------------------------------------
// 首页区块通用外壳
// ---------------------------------------------------------------------------

/// 首页的可折叠区块：标题在左、右侧「更多」入口，下面最多两行内容。
///
/// [content] 为空时整块不显示，避免首页出现空标题。
class HomeSection extends StatelessWidget {
  const HomeSection({
    super.key,
    required this.title,
    required this.onMore,
    required this.child,
    this.showMore = true,
  });

  final String title;

  /// 「更多」按钮行为；[showMore] 为 false 时不显示。
  final VoidCallback onMore;
  final bool showMore;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.xs,
            0,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: AppText.heading,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (showMore)
                TextButton(
                  onPressed: onMore,
                  style: TextButton.styleFrom(
                    foregroundColor: scheme.onSurfaceVariant,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                    ),
                    textStyle: Theme.of(context).textTheme.labelLarge
                        ?.copyWith(fontSize: AppText.rowSubtitle),
                  ),
                  child: const Text('更多'),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.xs,
            AppSpacing.page,
            AppSpacing.sm,
          ),
          child: child,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 封面型区块（榜单 / 歌单）
// ---------------------------------------------------------------------------

/// 首页封面区块：按「最多两行、横向滚动」展示。
///
/// 分类里只有一个条目时（如插件只给了一个榜单），封面没有比较意义，
/// 改成直接列出该榜单/歌单里的歌曲（最多三行）。
class HomeCoverSection extends StatelessWidget {
  const HomeCoverSection({
    super.key,
    required this.title,
    required this.items,
    required this.onMore,
    required this.onOpen,
    required this.trackLoader,
    this.showMore = true,
    this.maxRows = 2,
  });

  final String title;
  final List<MediaItem> items;
  final VoidCallback onMore;

  /// 是否有独立「更多」页；推荐位没有目录页时置 false。
  final bool showMore;

  /// 多条目时最多铺几行，超出的进「更多」页；null 表示全部铺开
  /// （「更多」页用这个值把整组铺完）。
  final int? maxRows;

  /// 打开条目详情（榜单 → 榜单歌曲页，歌单 → 歌单页）。
  final void Function(MediaItem item) onOpen;

  /// 单条目时把条目内歌曲拉出来展示。
  final Future<List<Track>> Function(MediaItem item) trackLoader;

  @override
  Widget build(BuildContext context) {
    // 单个条目：直接把里面的歌曲列出来。
    if (items.length == 1) {
      return HomeSection(
        title: title,
        onMore: onMore,
        showMore: showMore,
        child: _SingleItemTracks(item: items.first, loader: trackLoader),
      );
    }
    return HomeSection(
      title: title,
      onMore: onMore,
      showMore: showMore,
      child: CoverGrid(
        items: items,
        onOpen: onOpen,
        trackLoader: trackLoader,
        maxRows: maxRows,
      ),
    );
  }
}

/// 只有一个条目：把这个榜单/歌单里的歌曲横向铺开。
///
/// 与多条目分类相反：这里是**横向滚动**、竖向最多三行；卡片做得窄一些，
/// 一屏能横向看到更多首，竖向不滚。
class _SingleItemTracks extends ConsumerStatefulWidget {
  const _SingleItemTracks({required this.item, required this.loader});

  final MediaItem item;
  final Future<List<Track>> Function(MediaItem item) loader;

  @override
  ConsumerState<_SingleItemTracks> createState() => _SingleItemTracksState();
}

class _SingleItemTracksState extends ConsumerState<_SingleItemTracks> {
  List<Track>? _tracks;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final tracks = await widget.loader(widget.item);
      if (mounted) setState(() => _tracks = tracks);
    } catch (e, s) {
      // 界面上只给可操作提示，原始错误写日志，排查时还能看到真实原因。
      AppLogger.instance.warn(
        LogModule.plugin,
        '首页推荐位歌曲加载失败',
        fields: {'title': widget.item.title, 'kind': describeError(e)},
        exception: e,
        stack: s,
      );
      if (mounted) setState(() => _error = e);
    }
  }

  /// 插件按协议在缺凭证时抛 `AUTH_REQUIRED`（见 docs/plugin-format.md）。
  /// 兼容层也可能把它包成普通异常，所以再按文案兜一次。
  bool _looksLikeAuthError(Object? error) {
    if (error is PluginCallException && error.code == 'AUTH_REQUIRED') {
      return true;
    }
    final text = '$error';
    return text.contains('AUTH_REQUIRED') ||
        text.contains('需要登录') ||
        text.contains('登录已失效') ||
        text.contains('未登录') ||
        text.contains('凭证');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_error != null) {
      // 不把插件抛的原始异常直接显示给用户（形如「酷狗接口返回失败」），
      // 那既看不出该怎么处理，也把内部实现暴露在界面上。这里按登录态给
      // 出可操作的建议，原始错误留在日志里供排查。
      final needLogin = _looksLikeAuthError(_error);
      return Row(
        children: [
          Icon(
            needLogin ? Icons.lock_outline_rounded : Icons.cloud_off_rounded,
            size: 16,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              needLogin ? '登录已失效，请到插件管理重新登录' : '加载失败，稍后再试',
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      );
    }
    final tracks = _tracks;
    if (tracks == null) {
      return const SizedBox(
        height: 72,
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (tracks.isEmpty) {
      return Text(
        '暂无歌曲',
        style: TextStyle(
          fontSize: AppText.rowSubtitle,
          color: scheme.onSurfaceVariant,
        ),
      );
    }
    // 横向滚动、竖向最多三行：每列 3 首，超出往右滚；竖向不滚。
    // 单元格直接复用 TrackTile，行高与歌名/歌手/字号都和歌曲列表一致，
    // 不再用自制的窄卡（那版歌名挤成一行、没有歌手）。
    const rows = 3;
    // TrackTile 的自然行高（ListTile 两行 + 40 封面），实测 72。
    const rowHeight = TrackTile.coverSize + 32;
    final columns = (tracks.length / rows).ceil();
    return LayoutBuilder(
      builder: (context, constraints) {
        // 卡片宽度：窄屏至少放两列，宽屏最多四列，剩余空间横向滚动。
        final available =
            constraints.maxWidth - AppSpacing.page * 2 - AppSpacing.sm;
        final cardWidth = (available / 2).clamp(180.0, 300.0);
        return SizedBox(
          height: rowHeight * rows,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.page),
            itemCount: columns,
            itemBuilder: (context, column) {
              final start = column * rows;
              return SizedBox(
                width: cardWidth,
                child: Column(
                  children: [
                    for (var r = 0; r < rows; r++) ...[
                      if (start + r < tracks.length)
                        SizedBox(
                          height: rowHeight,
                          child: TrackTile(
                            item: tracks[start + r],
                            onTap: () => _play(tracks, start + r),
                          ),
                        ),
                    ],
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _play(List<Track> tracks, int index) async {
    try {
      await ref.read(playerActionsProvider).playFromList(tracks, index);
      if (mounted && ref.read(openPlayerOnPlayProvider)) {
        showPlayerSheet(context);
      }
    } catch (e) {
      if (mounted) TopToast.error('播放失败: $e');
    }
  }
}

// ---------------------------------------------------------------------------
// 榜单区块数据
// ---------------------------------------------------------------------------

/// 首页榜单区块。
///
/// 运行时把插件返回的 TopList / TopListGroup 统一成
/// `[{title, items}]`；这里按分组各铺一个封面区块，右上角「更多」进完整榜单页。
class HomeTopListSection extends ConsumerWidget {
  const HomeTopListSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugin = ref.watch(toplistPluginProvider);
    if (plugin == null) return const SizedBox.shrink();
    final lists = ref.watch(topListsProvider(plugin.id));
    return lists.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (groups) {
        final sections = <Widget>[];
        for (final group in groups) {
          final items = group.items;
          if (items.isEmpty) continue;
          final heading = group.title.trim();
          sections.add(
            HomeCoverSection(
              title: heading.isEmpty ? '榜单' : heading,
              items: items,
              onMore: () => context.push('/toplists'),
              onOpen: (item) => openTopList(context, plugin, item),
              trackLoader: (item) => _loadTopListTracks(ref, plugin, item),
            ),
          );
        }
        if (sections.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: sections,
        );
      },
    );
  }

  Future<List<Track>> _loadTopListTracks(
    WidgetRef ref,
    PluginRecord plugin,
    MediaItem item,
  ) async {
    final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
    final page = await rt.getTopListDetailPage(item, page: 1);
    return page.data;
  }
}

/// 打开某个榜单的歌曲页。
///
/// 首页点开的榜单要能「返回首页」而不是退到榜单目录：走独立的
/// `/toplist-detail` 路由，页面里只有这一个榜单，返回即回首页。
Future<void> openTopList(
  BuildContext context,
  PluginRecord plugin,
  MediaItem item,
) {
  return context.push(
    '/toplist-detail',
    extra: {'pluginId': plugin.id, 'item': item},
  );
}

// ---------------------------------------------------------------------------
// 推荐位区块数据
// ---------------------------------------------------------------------------

/// 推荐分组标题：插件可能返回空标题，统一兜底成「为你推荐」。
String groupTitle(String title) {
  final trimmed = title.trim();
  return trimmed.isEmpty ? '为你推荐' : trimmed;
}

/// 首页「为你推荐」区块。
///
/// 插件通过可选方法 `getRecommend` 返回推荐位（每日推荐 / 最近收听 /
/// 我的歌单等），每一项按歌单语义展示，点开走歌单详情。
class HomeRecommendSection extends ConsumerWidget {
  const HomeRecommendSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugin = ref.watch(recommendPluginProvider);
    if (plugin == null) return const SizedBox.shrink();
    final items = ref.watch(recommendPreviewProvider(plugin.id));
    return items.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (groups) {
        // 下标要保留原始顺序：推荐分组可能重名（多个空标题都会兜底成
        // 「为你推荐」），「更多」页按原始下标定位，不能按标题找。
        final visible = <({int index, RecommendGroup group})>[];
        for (var i = 0; i < groups.length; i++) {
          if (groups[i].items.isNotEmpty) {
            visible.add((index: i, group: groups[i]));
          }
        }
        if (visible.isEmpty) return const SizedBox.shrink();
        // 每组独立成一个区块：组内只有一个条目时直接列歌曲，多个条目时铺封面。
        return Column(
          children: [
            for (final entry in visible)
              HomeCoverSection(
                title: groupTitle(entry.group.title),
                items: entry.group.items,
                // 单条目分组：首页已经横向铺开全部歌曲，标题旁直接进歌单详情。
                // 多条目分组：只有首页两行装不下时才给「更多」，否则点进去
                // 只是把同一批封面再列一遍。
                showMore:
                    entry.group.items.length == 1 ||
                    entry.group.items.length > _homePreviewCapacity(context),
                onMore: () => entry.group.items.length == 1
                    ? context.push('/sheet', extra: entry.group.items.first)
                    : openRecommendGroup(
                        context,
                        index: entry.index,
                        title: groupTitle(entry.group.title),
                      ),
                onOpen: (sheet) => context.push('/sheet', extra: sheet),
                trackLoader: (sheet) => _loadSheetTracks(ref, plugin, sheet),
              ),
          ],
        );
      },
    );
  }

  Future<List<Track>> _loadSheetTracks(
    WidgetRef ref,
    PluginRecord plugin,
    MediaItem sheet,
  ) async {
    final res = await ref
        .read(pluginContentServiceProvider)
        .fetchSheetSongs(plugin, sheet, page: 1);
    return res.data;
  }

  /// 首页一个分组最多能铺下的条目数（两行）。
  ///
  /// 只有超出这个数量才需要「更多」：全都能看见时点进去只是把同一批
  /// 封面再列一遍。
  static int _homePreviewCapacity(BuildContext context) =>
      mediaGridColumns(context.windowClass) * 2;
}

// ---------------------------------------------------------------------------
// 推荐歌单区块数据
// ---------------------------------------------------------------------------

/// 首页推荐歌单区块。
class HomeSheetSection extends ConsumerWidget {
  const HomeSheetSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugin = ref.watch(sheetPluginProvider);
    if (plugin == null) return const SizedBox.shrink();
    final preview = ref.watch(recommendSheetsPreviewProvider(plugin.id));
    return preview.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (sheets) {
        return HomeCoverSection(
          title: '推荐歌单',
          items: sheets,
          onMore: () => context.push('/sheets'),
          onOpen: (sheet) => context.push('/sheet', extra: sheet),
          trackLoader: (sheet) => _loadSheetTracks(ref, plugin, sheet),
        );
      },
    );
  }

  Future<List<Track>> _loadSheetTracks(
    WidgetRef ref,
    PluginRecord plugin,
    MediaItem sheet,
  ) async {
    final res = await ref
        .read(pluginContentServiceProvider)
        .fetchSheetSongs(plugin, sheet, page: 1);
    return res.data;
  }
}
