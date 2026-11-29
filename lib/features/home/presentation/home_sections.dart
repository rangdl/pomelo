import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/presentation/playback_providers.dart';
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
  });

  final String title;
  final List<Map<String, dynamic>> items;
  final VoidCallback onMore;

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
        child: _SingleItemTracks(item: items.first, loader: trackLoader),
      );
    }
    return HomeSection(
      title: title,
      onMore: onMore,
      child: _CoverStrip(items: items, onOpen: onOpen),
    );
  }
}

/// 多个条目：横向滚动，固定两行。
class _CoverStrip extends StatelessWidget {
  const _CoverStrip({required this.items, required this.onOpen});

  final List<Map<String, dynamic>> items;
  final void Function(Map<String, dynamic> item) onOpen;

  /// 封面边长与文字区的实际高度（用固定尺寸而不是比例，避免不同屏幕下
  /// 网格单元格被算矮导致 PosterCard 溢出）。
  static const double _coverSize = 112;
  static const double _textHeight = 46;
  static const double _cellHeight = _coverSize + _textHeight;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: _cellHeight * 2 + AppSpacing.gridGap,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        itemCount: (items.length / 2).ceil(),
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.gridGap),
        itemBuilder: (context, column) {
          // 每列两行，上下排布。
          final top = column * 2;
          final bottom = top + 1;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _Cell(
                item: items[top],
                size: _coverSize,
                height: _cellHeight,
                onOpen: onOpen,
              ),
              const SizedBox(height: AppSpacing.gridGap),
              if (bottom < items.length)
                _Cell(
                  item: items[bottom],
                  size: _coverSize,
                  height: _cellHeight,
                  onOpen: onOpen,
                ),
            ],
          );
        },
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

/// 只有一个条目：直接列出里面的歌曲（横向滚动，最多三行）。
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
    return SizedBox(
      height: TrackCard.height * 3 + AppSpacing.sm * 2,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        itemCount: tracks.length,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.sm),
        itemBuilder: (context, i) {
          final track = tracks[i];
          return SizedBox(
            width: TrackCard.width,
            height: TrackCard.height,
            child: TrackCard(item: track, onTap: () => _play(tracks, i)),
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

/// 首页歌曲卡：小封面 + 歌名 + 歌手，高度固定便于三行排布。
class TrackCard extends ConsumerWidget {
  const TrackCard({super.key, required this.item, required this.onTap});

  final Map<String, dynamic> item;
  final VoidCallback onTap;

  static const double width = 96;

  /// 封面 + 间距 + 两行文字（与 _Cell 的文字高度一致）。
  static const double height = 96 + 46;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final playing = ref.watch(nowPlayingProvider);
    final isCurrent =
        playing != null &&
        '${playing['id'] ?? playing['title'] ?? ''}' ==
            '${item['id'] ?? item['title'] ?? ''}' &&
        '${playing['_pluginId'] ?? ''}' == '${item['_pluginId'] ?? ''}';
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.cardBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            children: [
              ClipRRect(
                borderRadius: AppRadius.cardBorder,
                child: SizedBox(
                  width: width,
                  height: width,
                  child: CoverImage(
                    url: trackArtwork(item),
                    decodeWidth: width,
                    iconSize: 24,
                  ),
                ),
              ),
              if (isCurrent)
                const Positioned(
                  right: 6,
                  bottom: 6,
                  child: Icon(
                    Icons.graphic_eq_rounded,
                    color: Colors.white,
                    size: 18,
                  ),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs + 2),
          Text(
            '${item['title'] ?? '未知'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppText.cardTitle,
              fontWeight: FontWeight.w600,
              color: isCurrent ? scheme.primary : null,
            ),
          ),
          Text(
            '${item['artist'] ?? ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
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

/// 首页榜单区块：把插件返回的所有分组摊平成一组，标题沿用「榜单」。
///
/// 只有一个分组且只有一个榜单时，直接展示该榜单的歌曲。
class HomeTopListSection extends ConsumerWidget {
  const HomeTopListSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plugin = ref.watch(toplistPluginProvider);
    if (plugin == null) return const SizedBox.shrink();
    final groups = ref.watch(topListGroupsProvider(plugin.id));
    return groups.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (list) {
        final items = [for (final group in list) ...group.items];
        if (items.isEmpty) return const SizedBox.shrink();
        return HomeCoverSection(
          title: '榜单',
          items: items,
          onMore: () => context.push('/toplists'),
          onOpen: (item) => openTopList(context, plugin, item),
          trackLoader: (item) => _loadTopListTracks(ref, plugin, item),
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
