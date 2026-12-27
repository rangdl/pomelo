import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/comment.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/paging/paged_controller.dart';
import '../../../shared/share/share_actions.dart';
import '../../../shared/ui/duration_fmt.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
import '../../../shared/widgets/context_menu.dart';
import '../../../shared/widgets/cover_image.dart';
import '../../../shared/widgets/paged_view.dart';
import '../../download/presentation/download_actions.dart';
import '../../library/presentation/playlist_picker.dart';
import '../../library/presentation/track_rating.dart';
import '../../playback/application/player_actions.dart';
import '../application/plugin_content_service.dart';
import '../compat/media_adapter.dart';
import '../domain/comment_fields.dart';
import 'plugin_providers.dart';

/// 歌曲行尾部的「更多」入口：歌曲详情 / 评论。
///
/// 只有来源插件实现了对应能力时才出现，避免点了才报"不支持"。
class TrackMoreButton extends ConsumerWidget {
  const TrackMoreButton({super.key, required this.item});

  final Track item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ownerId = item.pluginId;
    final repo = ref.watch(pluginRepositoryProvider).value;
    final plugin = ownerId == null
        ? null
        : repo?.plugins.where((p) => p.id == ownerId).firstOrNull;
    final canInfo = plugin?.supportedMethods.contains('getMusicInfo') ?? false;
    final canComments =
        plugin?.supportedMethods.contains('getMusicComments') ?? false;
    if (!canInfo && !canComments) return const SizedBox.shrink();

    return PopupMenuButton<String>(
      tooltip: '更多',
      position: PopupMenuPosition.under,
      icon: const Icon(Icons.more_vert_rounded, size: 20),
      onSelected: (value) {
        if (value == 'info') {
          showTrackInfoSheet(context, ref, item);
        } else {
          showTrackCommentsSheet(context, ref, item);
        }
      },
      itemBuilder: (context) => [
        if (canInfo) const PopupMenuItem(value: 'info', child: Text('歌曲详情')),
        if (canComments)
          const PopupMenuItem(value: 'comments', child: Text('评论')),
      ],
    );
  }
}

/// 曲目右键 / 长按菜单（规范 §5.1）：移动端底部弹层、桌面端跟随指针。
///
/// 菜单项固定为「播放 / 下一首播放 / 加入歌单 / 评分 / 下载 / 分享 /
/// 查看专辑 / 查看歌手」，专辑与歌手项只在曲目带有对应 id 时出现。
void showTrackContextMenu(
  BuildContext context,
  WidgetRef ref,
  Track item, {
  Offset? position,
}) {
  final album = albumFromTrack(item);
  final artist = artistFromTrack(item);
  showAppContextMenu<void>(
    context: context,
    position: position,
    title: item.title,
    items: [
      AppMenuItem(
        label: '播放',
        icon: Icons.play_arrow_rounded,
        onTap: () => ref.read(playerActionsProvider).playItem(item),
      ),
      AppMenuItem(
        label: '下一首播放',
        icon: Icons.queue_play_next_rounded,
        onTap: () => ref.read(playerActionsProvider).playNext([item]),
      ),
      AppMenuItem(
        label: '加入歌单',
        icon: Icons.playlist_add_rounded,
        onTap: () => showAddToPlaylistSheet(context, ref, item),
      ),
      AppMenuItem(
        label: '评分',
        icon: Icons.star_outline_rounded,
        onTap: () => showTrackRatingSheet(context, item),
      ),
      AppMenuItem(
        label: '下载',
        icon: Icons.download_rounded,
        onTap: () => showDownloadQualitySheet(context, ref, [item]),
      ),
      AppMenuItem(
        label: '分享',
        icon: Icons.share_rounded,
        onTap: () => shareTrack(context, item, link: shareLinkOfTrack(item)),
      ),
      if (album != null)
        AppMenuItem(
          label: '查看专辑',
          icon: Icons.album_rounded,
          onTap: () => context.push('/album', extra: album),
        ),
      if (artist != null)
        AppMenuItem(
          label: '查看歌手',
          icon: Icons.person_rounded,
          onTap: () => context.push('/artist', extra: artist),
        ),
    ],
  );
}

/// 歌曲详情弹层。
Future<void> showTrackInfoSheet(
  BuildContext context,
  WidgetRef ref,
  Track item,
) {
  return showAppModal<void>(
    context: context,
    title: '歌曲详情',
    body: (ctx) => _TrackInfoSheet(item: item),
  );
}

class _TrackInfoSheet extends ConsumerStatefulWidget {
  const _TrackInfoSheet({required this.item});

  final Track item;

  @override
  ConsumerState<_TrackInfoSheet> createState() => _TrackInfoSheetState();
}

class _TrackInfoSheetState extends ConsumerState<_TrackInfoSheet> {
  Track? _info;
  bool _loading = true;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info = await ref
          .read(pluginContentServiceProvider)
          .fetchMusicInfo(widget.item);
      if (!mounted) return;
      setState(() {
        _info = info;
        _loading = false;
      });
    } catch (e) {
      // 拉取详情失败不影响展示已有信息，只把错误收口掉。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = '获取详情失败: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // 详情接口返回的是补齐后的宿主曲目；缺失时用原条目兜底。
    final merged = _info ?? widget.item;
    final artwork = merged.artwork;
    final artistText = merged.artist;
    // 码率/格式属于来源属性，且一个来源下有多档：优先展示当前可用档位，
    // 没有档位信息时退回「可用音质」列表。
    final variantText = _variantSummary(merged);
    final rows = <MapEntry<String, String>>[
      if (merged.album.isNotEmpty) MapEntry('专辑', merged.album),
      if (merged.duration != null)
        MapEntry('时长', formatDuration(merged.duration!)),
      if (artistText.isNotEmpty) MapEntry('歌手', artistText),
      if (merged.genre.isNotEmpty) MapEntry('流派', merged.genre),
      if (merged.releaseDate.isNotEmpty) MapEntry('发行日期', merged.releaseDate),
      if (variantText.isNotEmpty) MapEntry('音质', variantText),
      if ((merged.sourceKey ?? '').isNotEmpty)
        MapEntry('音源', merged.sourceKey!),
    ];

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.lg,
          AppSpacing.lg,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ClipRRect(
                  borderRadius: AppRadius.badgeBorder,
                  child: SizedBox(
                    width: 56,
                    height: 56,
                    child: CoverImage(url: artwork, decodeWidth: 56),
                  ),
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        merged.title.isEmpty ? '未知' : merged.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppText.heading,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        artistText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),
            if (_loading)
              const Center(
                child: Padding(
                  padding: EdgeInsets.all(AppSpacing.lg),
                  child: CircularProgressIndicator(),
                ),
              )
            else ...[
              for (final row in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 72,
                        child: Text(
                          row.key,
                          style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                      ),
                      Expanded(child: Text(row.value)),
                    ],
                  ),
                ),
              if (rows.isEmpty)
                Text(
                  '该插件未返回更多信息',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              if (_errorText != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _errorText!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
            const SizedBox(height: AppSpacing.lg),
          ],
        ),
      ),
    );
  }
}

/// 评论弹层。
///
/// 排版参考主流音乐 App：头像 + 昵称一行，正文一行，最下面是
/// 「时间 · 地区」与点赞/回复按钮同一行，楼中楼用缩进块展示。
/// 插件给了什么就显示什么——咪咕没有时间/地区，那一行就只显示赞与回复，
/// 不会留空占位。
Future<void> showTrackCommentsSheet(
  BuildContext context,
  WidgetRef ref,
  Track item,
) {
  // 统一走 showAppPanel：桌面右侧面板、移动端底部 sheet，由框架按 tier 分流。
  // 移动端用框架的上限语义 `maxHeightFactor`：评论少 / 空态按内容收缩，
  // 长列表才封顶到 AppLayout.mobileListSheetHeightFactor 并在内部滚动（规范 §6）；
  // 桌面右侧面板是紧约束，仍铺满高度。
  return showAppPanel<void>(
    context: context,
    title: '评论',
    maxHeightFactor: AppLayout.mobileListSheetHeightFactor,
    body: (ctx) => _CommentsSheet(item: item),
  );
}

class _CommentsSheet extends ConsumerStatefulWidget {
  const _CommentsSheet({required this.item});

  final Track item;

  @override
  ConsumerState<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends ConsumerState<_CommentsSheet> {
  late final PagedController<Comment> _paged;

  /// 已展开楼中楼的评论下标（默认折叠，避免刷屏）。
  final Set<int> _expanded = {};

  @override
  void initState() {
    super.initState();
    _paged = PagedController<Comment>(_loadPage);
    _paged.start();
  }

  @override
  void dispose() {
    _paged.dispose();
    super.dispose();
  }

  Future<({List<Comment> data, bool isEnd})> _loadPage(int page) {
    return ref
        .read(pluginContentServiceProvider)
        .fetchMusicComments(widget.item, page: page);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ValueListenableBuilder<AsyncValue<PagedState<Comment>>>(
      valueListenable: _paged,
      builder: (context, async, _) {
        final state = async.value;
        final comments = state?.items ?? const <Comment>[];
        // mainAxisSize.min + 列表 shrinkWrap：内容少时按内容高度收缩，
        // 超出上限（框架 maxHeightFactor）时由列表自己滚动。
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xs),
              child: Row(
                children: [
                  Text(
                    comments.isEmpty ? '评论' : '全部评论',
                    style: const TextStyle(
                      fontSize: AppText.rowTitle,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  if (comments.isNotEmpty)
                    Text(
                      '${comments.length}',
                      style: TextStyle(
                        fontSize: AppText.compact,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            Flexible(
              child: PagedView<Comment>(
                controller: _paged,
                errorTitle: '加载评论失败',
                // 空态 / 加载态也用内容高度，不撑满上限。
                loading: const Padding(
                  padding: EdgeInsets.symmetric(vertical: AppSpacing.xl),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ],
                  ),
                ),
                empty: Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
                  child: Text(
                    '暂无评论',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                ),
                builder: (context, state) => ListView.builder(
                  shrinkWrap: true,
                  itemCount: state.items.length + 1,
                  itemBuilder: (context, index) {
                    if (index == state.items.length) {
                      return _buildFooter(context, state);
                    }
                    final comment = state.items[index];
                    return _CommentTile(
                      comment: comment,
                      expanded: _expanded.contains(index),
                      onToggleReplies: () => setState(() {
                        if (!_expanded.remove(index)) _expanded.add(index);
                      }),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildFooter(BuildContext context, PagedState<Comment> state) {
    if (!state.hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        child: Center(
          child: Text(
            '没有更多评论了',
            style: TextStyle(
              fontSize: AppText.compact,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    if (state.error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Center(
          child: TextButton(
            onPressed: _paged.load,
            child: const Text('加载失败，重试'),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Center(
        child: state.loadingMore
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : TextButton(onPressed: _paged.load, child: const Text('查看更多评论')),
      ),
    );
  }
}

/// 单条评论：头像 + 昵称 / 正文 / (时间·地区 · 赞 · 回复) / 楼中楼。
///
/// 昵称与正文采用「块状」而非 ListTile——ListTile 的 leading 高度会
/// 把长评论挤成怪异的行高，块状布局随内容自然伸缩。
class _CommentTile extends StatelessWidget {
  const _CommentTile({
    required this.comment,
    required this.expanded,
    required this.onToggleReplies,
  });

  final Comment comment;
  final bool expanded;
  final VoidCallback onToggleReplies;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final author = comment.author;
    final body = comment.body;
    final location = comment.location;
    final time = commentTimeText(comment.createAt);
    final likes = comment.likes;
    final replies = comment.replies;
    final replyCount = comment.effectiveReplyCount;

    // 只拼接实际存在的部分，避免出现「 ·  · 」这种空占位。
    final meta = [time, location].where((e) => e.isNotEmpty).join(' · ');

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.page,
        vertical: AppSpacing.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Avatar(url: comment.avatar),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppText.rowSubtitle,
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: const TextStyle(
                    fontSize: AppText.rowTitle,
                    height: 1.45,
                  ),
                ),
                if (meta.isNotEmpty || likes > 0) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      if (meta.isNotEmpty)
                        Expanded(
                          child: Text(
                            meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppText.compact,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      else
                        const Spacer(),
                      _CountAction(
                        icon: Icons.thumb_up_outlined,
                        // 0 也显示，与主流 App 一致（便于确认「确实没人赞」）。
                        label: _compactCount(likes),
                      ),
                      const SizedBox(width: AppSpacing.md),
                      _CountAction(
                        icon: Icons.chat_bubble_outline_rounded,
                        label: replyCount > 0 ? _compactCount(replyCount) : '',
                      ),
                    ],
                  ),
                ],
                // 楼中楼：有回复才显示入口，点击展开。
                if (replies.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  _ReplySection(
                    replies: replies,
                    expanded: expanded,
                    onToggle: onToggleReplies,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 圆形头像（无头像时用占位图标）。
class _Avatar extends StatelessWidget {
  const _Avatar({required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (url.isEmpty) {
      return CircleAvatar(
        radius: 17,
        backgroundColor: scheme.surfaceContainerHighest,
        child: Icon(
          Icons.person_rounded,
          size: 19,
          color: scheme.onSurfaceVariant,
        ),
      );
    }
    return ClipOval(
      child: SizedBox(
        width: 34,
        height: 34,
        child: CoverImage(url: url, decodeWidth: 34),
      ),
    );
  }
}

/// 赞 / 回复这类「图标 + 数字」的小按钮（静态展示，不提供点赞能力）。
class _CountAction extends StatelessWidget {
  const _CountAction({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 15, color: scheme.onSurfaceVariant),
        if (label.isNotEmpty) ...[
          const SizedBox(width: 3),
          Text(
            label,
            style: TextStyle(
              fontSize: AppText.compact,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

/// 楼中楼：折叠时显示「N 条回复 ⌄」，展开后缩进展示。
class _ReplySection extends StatelessWidget {
  const _ReplySection({
    required this.replies,
    required this.expanded,
    required this.onToggle,
  });

  final List<Comment> replies;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (!expanded) {
      return Material(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(AppRadius.badge),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          mouseCursor: AppInteraction.clickCursor,
          onTap: onToggle,
          borderRadius: BorderRadius.circular(AppRadius.badge),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${replies.length} 条回复',
                  style: TextStyle(
                    fontSize: AppText.compact,
                    color: scheme.primary,
                  ),
                ),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 16,
                  color: scheme.primary,
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final reply in replies)
          Container(
            margin: const EdgeInsets.only(top: AppSpacing.xs),
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(AppRadius.badge),
            ),
            child: RichText(
              text: TextSpan(
                // RichText 不继承 DefaultTextStyle，主题字体要显式带上。
                style:
                    (Theme.of(context).textTheme.bodyMedium ??
                            const TextStyle())
                        .copyWith(fontSize: AppText.rowSubtitle, height: 1.4),
                children: [
                  TextSpan(
                    text: '${reply.author}：',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  TextSpan(
                    text: reply.body,
                    style: TextStyle(color: scheme.onSurface),
                  ),
                ],
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: InkWell(
            mouseCursor: AppInteraction.clickCursor,
            onTap: onToggle,
            borderRadius: BorderRadius.circular(AppRadius.badge),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.xs,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '收起',
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: scheme.primary,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 大数字压缩：12345 → 1.2万。0 显示为「0」。
String _compactCount(int value) {
  if (value < 10000) return '$value';
  final wan = value / 10000;
  return wan >= 100 ? '${wan.round()}万' : '${wan.toStringAsFixed(1)}万';
}

/// 详情页的「音质」一行。
///
/// 同一来源可支持多档（128k / 320k / flac / flac24bit），所以这里展示
/// 可用档位列表，而不是原来的单值「码率 + 格式」。插件不声明档位时返回空串，
/// 该行不显示。
String _variantSummary(Track track) {
  final variants = track.primarySource?.variants ?? const <TrackVariant>[];
  final available = variants.where((v) => v.available).toList();
  if (available.isEmpty) return '';
  final names = available.map((v) => v.qualityKey).toList();
  final formats = available
      .map((v) => v.format)
      .whereType<String>()
      .where((f) => f.isNotEmpty)
      .toSet();
  final suffix = formats.isEmpty ? '' : ' · ${formats.join('/')}';
  return '${names.join(' / ')}$suffix';
}
