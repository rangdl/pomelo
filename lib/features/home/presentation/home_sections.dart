import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/player_sheet.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/domain/track_origin.dart';
import '../../plugins/presentation/discover_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/presentation/toplists_providers.dart';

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
                    textStyle: const TextStyle(fontSize: AppText.rowSubtitle),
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
  });

  final String title;
  final List<Map<String, dynamic>> items;
  final VoidCallback onMore;

  /// 是否有独立「更多」页；推荐位没有目录页时置 false。
  final bool showMore;

  /// 打开条目详情（榜单 → 榜单歌曲页，歌单 → 歌单页）。
  final void Function(Map<String, dynamic> item) onOpen;

  /// 单条目时把条目内歌曲拉出来展示。
  final Future<List<Map<String, dynamic>>> Function(Map<String, dynamic> item)
  trackLoader;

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
      child: _CoverStrip(items: items, onOpen: onOpen),
    );
  }
}

/// 多个条目：**不横向滚动**，按当前窗口铺成最多两行网格，多余的进「更多」。
class _CoverStrip extends StatelessWidget {
  const _CoverStrip({required this.items, required this.onOpen});

  final List<Map<String, dynamic>> items;
  final void Function(Map<String, dynamic> item) onOpen;

  /// 封面边长与文字区的实际高度（用固定尺寸而不是比例，避免不同屏幕下
  /// 网格单元格被算矮导致 PosterCard 溢出）。
  static const double _coverSize = 112;
  static const double _textHeight = 46;
  static const double _cellHeight = _coverSize + _textHeight;

  /// 最多铺两行；一行能放几个由窗口分级决定，放不下的去「更多」。
  static const int _maxRows = 2;

  @override
  Widget build(BuildContext context) {
    final columns = mediaGridColumns(context.windowClass);
    final capacity = columns * _maxRows;
    final visible = items.take(capacity).toList();
    return GridView.builder(
      shrinkWrap: true,
      // 首页整体竖向滚动，这里不自己滚：铺满两行即可。
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: AppSpacing.gridGap,
        crossAxisSpacing: AppSpacing.gridGap,
        childAspectRatio: _coverSize / (_cellHeight + 8),
      ),
      itemCount: visible.length,
      itemBuilder: (context, i) => _Cell(
        item: visible[i],
        size: _coverSize,
        height: _cellHeight,
        onOpen: onOpen,
      ),
    );
  }
}

/// 单个封面格：固定封面边长 + 标题/副标题，尺寸由外部给定。
class _Cell extends StatelessWidget {
  const _Cell({
    required this.item,
    required this.size,
    required this.height,
    required this.onOpen,
  });

  final Map<String, dynamic> item;
  final double size;
  final double height;
  final void Function(Map<String, dynamic> item) onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cover = trackArtwork(item);
    final desc = '${item['description'] ?? item['playCount'] ?? ''}';
    return SizedBox(
      width: size,
      height: height,
      child: InkWell(
        onTap: () => onOpen(item),
        borderRadius: AppRadius.cardBorder,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ClipRRect(
              borderRadius: AppRadius.cardBorder,
              child: SizedBox(
                width: size,
                height: size,
                child: cover.isEmpty
                    ? ColoredBox(
                        color: scheme.surfaceContainerHigh,
                        child: Icon(
                          Icons.leaderboard_rounded,
                          size: 32,
                          color: scheme.onSurfaceVariant,
                        ),
                      )
                    : CoverImage(
                        url: cover,
                        decodeWidth: size,
                        icon: Icons.leaderboard_rounded,
                        iconSize: 32,
                      ),
              ),
            ),
            const SizedBox(height: AppSpacing.xs + 2),
            Text(
              '${item['title'] ?? item['name'] ?? '未命名'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: AppText.cardTitle,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (desc.isNotEmpty)
              Text(
                desc,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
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

  final Map<String, dynamic> item;
  final Future<List<Map<String, dynamic>>> Function(Map<String, dynamic> item)
  loader;

  @override
  ConsumerState<_SingleItemTracks> createState() => _SingleItemTracksState();
}

class _SingleItemTracksState extends ConsumerState<_SingleItemTracks> {
  List<Map<String, dynamic>>? _tracks;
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
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_error != null) {
      return Text(
        '加载失败: $_error',
        style: TextStyle(
          fontSize: AppText.rowSubtitle,
          color: scheme.onSurfaceVariant,
        ),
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
    const rows = 3;
    const cardWidth = 104.0;
    const cardHeight = 46.0;
    final columns = (tracks.length / rows).ceil();
    return SizedBox(
      height: cardHeight * rows,
      child: ListView.builder(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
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
                      height: cardHeight,
                      child: _TrackCell(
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
  }

  Future<void> _play(List<Map<String, dynamic>> tracks, int index) async {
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

/// 窄版歌曲格：小封面 + 单行歌名（横向三行排布时用，比 TrackTile 窄）。
class _TrackCell extends StatelessWidget {
  const _TrackCell({required this.item, required this.onTap});

  final Map<String, dynamic> item;
  final VoidCallback onTap;

  static const double _cover = 32;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.badgeBorder,
      child: Row(
        children: [
          ClipRRect(
            borderRadius: AppRadius.badgeBorder,
            child: SizedBox(
              width: _cover,
              height: _cover,
              child: CoverImage(
                url: trackArtwork(item),
                decodeWidth: _cover,
                iconSize: 16,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '${item['title'] ?? '未知'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppText.rowSubtitle,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 榜单区块数据
// ---------------------------------------------------------------------------

/// 首页榜单区块。
///
/// 插件 `getTopLists` 可返回 `TopList[]` 或分组的 `TopListGroup[]`，运行时
/// 统一成 `[{title, items}]`；这里按分组各铺一个封面区块，右上角「更多」
/// 进完整榜单页。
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
          final items = (group['items'] as List?)
                  ?.whereType<Map>()
                  .map((e) => e.cast<String, dynamic>())
                  .toList() ??
              const <Map<String, dynamic>>[];
          if (items.isEmpty) continue;
          final groupTitle = '${group['title'] ?? ''}'.trim();
          sections.add(
            HomeCoverSection(
              title: groupTitle.isEmpty ? '榜单' : groupTitle,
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

  Future<List<Map<String, dynamic>>> _loadTopListTracks(
    WidgetRef ref,
    PluginRecord plugin,
    Map<String, dynamic> item,
  ) async {
    final rt = await ref.read(pluginRuntimeProvider(plugin.id).future);
    final page = await rt.getTopListDetailPage(item, page: 1);
    return page.data.map((s) => tagTrackOrigin(s, plugin)).toList();
  }
}

/// 打开某个榜单的歌曲页。
///
/// 首页点开的榜单要能「返回首页」而不是退到榜单目录：走独立的
/// `/toplist-detail` 路由，页面里只有这一个榜单，返回即回首页。
Future<void> openTopList(
  BuildContext context,
  PluginRecord plugin,
  Map<String, dynamic> item,
) {
  return context.push(
    '/toplist-detail',
    extra: {'pluginId': plugin.id, 'item': item},
  );
}

// ---------------------------------------------------------------------------
// 推荐位区块数据
// ---------------------------------------------------------------------------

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
      data: (sheets) {
        if (sheets.isEmpty) return const SizedBox.shrink();
        return HomeCoverSection(
          title: '为你推荐',
          items: sheets,
          showMore: false,
          onMore: () {},
          onOpen: (sheet) => context.push('/sheet', extra: sheet),
          trackLoader: (sheet) => _loadSheetTracks(ref, plugin, sheet),
        );
      },
    );
  }

  Future<List<Map<String, dynamic>>> _loadSheetTracks(
    WidgetRef ref,
    PluginRecord plugin,
    Map<String, dynamic> sheet,
  ) async {
    final res = await ref
        .read(playerActionsProvider)
        .fetchSheetSongs(plugin, sheet, page: 1);
    return res.data;
  }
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

  Future<List<Map<String, dynamic>>> _loadSheetTracks(
    WidgetRef ref,
    PluginRecord plugin,
    Map<String, dynamic> sheet,
  ) async {
    final res = await ref
        .read(playerActionsProvider)
        .fetchSheetSongs(plugin, sheet, page: 1);
    return res.data;
  }
}
