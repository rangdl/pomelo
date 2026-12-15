import 'package:flutter/material.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';

/// 多个条目：**不横向滚动**，按当前窗口铺成网格，多余的进「更多」。
class CoverGrid extends StatelessWidget {
  const CoverGrid({
    super.key,
    required this.items,
    required this.onOpen,
    required this.trackLoader,
    this.maxRows = 2,
  });

  final List<MediaItem> items;
  final void Function(MediaItem item) onOpen;

  /// 条目自身没有封面时，用它捞一次首曲来兜底（见 [_Cell]）。
  final Future<List<Track>> Function(MediaItem item) trackLoader;

  /// 最多铺几行，超出的不显示（由「更多」页承接）；null 表示全部铺开。
  final int? maxRows;

  /// 单元格比例：封面是正方形，下方是标题 + 副标题两行文字。
  ///
  /// 不再写死像素尺寸——那样网格算出的高度（宽度 / childAspectRatio）
  /// 会和内容不一致，InkWell 的高亮框就会比卡片大一圈、右下露出灰边。
  /// 0.72 与 mediaGridDelegate 的默认值一致，封面 1:1 后文字区约 40。
  static const double _cellAspectRatio = 0.72;

  /// 最多铺两行；一行能放几个由窗口分级决定，放不下的去「更多」。
  static const int _defaultMaxRows = 2;

  @override
  Widget build(BuildContext context) {
    final columns = mediaGridColumns(context.windowClass);
    final limited = maxRows != null;
    final visible = limited
        ? items.take(columns * (maxRows ?? _defaultMaxRows)).toList()
        : items;
    return GridView.builder(
      shrinkWrap: true,
      // 首页整体竖向滚动，这里不自己滚：铺满两行即可。
      //
      // maxRows == null（「更多」页）时也必须关掉自身滚动：外层已经套了
      // SingleChildScrollView 来承载整页滚动与底部留白，内层再滚动会把
      // 外层的 padding 吃掉——表现就是「滚到底最后一行仍被胶囊压住」。
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: AppSpacing.gridGap,
        crossAxisSpacing: AppSpacing.gridGap,
        childAspectRatio: _cellAspectRatio,
      ),
      itemCount: visible.length,
      itemBuilder: (context, i) =>
          _Cell(item: visible[i], onOpen: onOpen, loader: trackLoader),
    );
  }
}

/// 单个封面格：正方形封面 + 标题/副标题。
///
/// 尺寸完全由网格单元格决定，内部不再写死宽高，保证点击高亮框与内容一致。
class _Cell extends StatefulWidget {
  const _Cell({required this.item, required this.onOpen, required this.loader});

  final MediaItem item;
  final void Function(MediaItem item) onOpen;

  /// 条目没有封面时，用该条目内第一首歌的封面兜底。
  final Future<List<Track>> Function(MediaItem item) loader;

  @override
  State<_Cell> createState() => _CellState();
}

class _CellState extends State<_Cell> {
  /// 从首曲兜底拿到的封面；条目自带封面时始终为 null。
  String? _fallbackArtwork;

  /// 兜底请求进行中：避免同一格被重复触发（rebuild / 复用都会再调一次）。
  bool _loadingCover = false;

  @override
  void initState() {
    super.initState();
    if (widget.item.artwork.isEmpty) _loadFallbackCover();
  }

  @override
  void didUpdateWidget(_Cell oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 网格可能被复用去显示另一个条目（滚动/换插件），需要重新兜底。
    final changed =
        widget.item.id != oldWidget.item.id ||
        widget.item.title != oldWidget.item.title;
    if (changed) {
      _fallbackArtwork = null;
    }
    // 换成另一个条目、或这个条目在刷新后终于有了封面之外的情况，
    // 都需要（重新）尝试兜底。
    if (widget.item.artwork.isEmpty && (changed || _fallbackArtwork == null)) {
      _loadFallbackCover();
    }
  }

  /// 插件可能不给条目封面（如酷狗概念版的「最近收听」只给了标题），
  /// 此时用集合里第一首有封面的歌补上，避免整格显示默认占位图。
  Future<void> _loadFallbackCover() async {
    if (_loadingCover) return;
    _loadingCover = true;
    try {
      final tracks = await widget.loader(widget.item);
      final cover = tracks
          .map((t) => t.artwork)
          .where((url) => url.trim().isNotEmpty)
          .firstOrNull;
      if (!mounted || cover == null) return;
      setState(() => _fallbackArtwork = cover);
    } catch (_) {
      // 兜底失败就继续显示占位图，不影响卡片可点击；原始错误与首页
      // 歌曲加载失败走同一条日志路径，这里不重复记录。
    } finally {
      _loadingCover = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final item = widget.item;
    final cover = item.artwork.isNotEmpty
        ? item.artwork
        : (_fallbackArtwork ?? '');
    final desc = item.description;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.maxWidth;
        // 用 Material + clipBehavior 把 hover/highlight 一起裁成圆角：
        // InkWell 的 borderRadius 只作用于水波纹，高亮层仍是矩形，
        // 桌面端悬停时会在卡片外露出一圈灰色方块。
        return Material(
          type: MaterialType.transparency,
          borderRadius: AppRadius.cardBorder,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => widget.onOpen(item),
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
                  item.title.isEmpty ? '未命名' : item.title,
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
      },
    );
  }
}
