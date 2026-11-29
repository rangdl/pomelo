import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
import '../../../shared/widgets/cover_image.dart';
import '../../../shared/widgets/track_tile.dart';
import '../../playback/application/player_actions.dart';
import '../domain/comment_fields.dart';
import 'plugin_providers.dart';

/// 歌曲行尾部的「更多」入口：歌曲详情 / 评论。
///
/// 只有来源插件实现了对应能力时才出现，避免点了才报"不支持"。
class TrackMoreButton extends ConsumerWidget {
  const TrackMoreButton({super.key, required this.item});

  final Map<String, dynamic> item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ownerId = item['_pluginId'] as String?;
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

/// 歌曲详情弹层。
Future<void> showTrackInfoSheet(
  BuildContext context,
  WidgetRef ref,
  Map<String, dynamic> item,
) {
  return showAppModal<void>(
    context: context,
    title: '歌曲详情',
    isScrollControlled: true,
    body: (ctx) => _TrackInfoSheet(item: item),
  );
}

class _TrackInfoSheet extends ConsumerStatefulWidget {
  const _TrackInfoSheet({required this.item});

  final Map<String, dynamic> item;

  @override
  ConsumerState<_TrackInfoSheet> createState() => _TrackInfoSheetState();
}

class _TrackInfoSheetState extends ConsumerState<_TrackInfoSheet> {
  Map<String, dynamic>? _info;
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
          .read(playerActionsProvider)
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
    final merged = {...widget.item, ...?_info};
    final artwork = trackArtwork(merged);
    final rows = <MapEntry<String, String>>[
      if (_text(merged['album'] ?? merged['albumName']) != null)
        MapEntry('专辑', _text(merged['album'] ?? merged['albumName'])!),
      if (_duration(merged) != null) MapEntry('时长', _duration(merged)!),
      if (_text(merged['artist']) != null)
        MapEntry('歌手', _text(merged['artist'])!),
      if (_text(merged['genre']) != null)
        MapEntry('流派', _text(merged['genre'])!),
      if (_text(merged['releaseDate']) != null)
        MapEntry('发行日期', _text(merged['releaseDate'])!),
      if (_text(merged['bitrate']) != null)
        MapEntry('码率', _text(merged['bitrate'])!),
      if (_text(merged['format']) != null)
        MapEntry('格式', _text(merged['format'])!),
      if (_text(merged['_sourceKey']) != null)
        MapEntry('音源', _text(merged['_sourceKey'])!),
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
                        '${merged['title'] ?? '未知'}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: AppText.heading,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${merged['artist'] ?? ''}',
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
                  padding: EdgeInsets.all(16),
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

  String? _text(dynamic value) {
    if (value == null) return null;
    final text = '$value'.trim();
    return text.isEmpty ? null : text;
  }

  String? _duration(Map<String, dynamic> data) {
    final interval = _text(data['interval']);
    if (interval != null) return interval;
    final seconds = data['duration'];
    if (seconds is num && seconds > 0) {
      final d = Duration(seconds: seconds.round());
      final mm = d.inMinutes.remainder(60).toString().padLeft(2, '0');
      final ss = d.inSeconds.remainder(60).toString().padLeft(2, '0');
      return d.inHours > 0 ? '${d.inHours}:$mm:$ss' : '$mm:$ss';
    }
    return null;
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
  Map<String, dynamic> item,
) {
  return showAppModal<void>(
    context: context,
    title: '评论',
    isScrollControlled: true,
    body: (ctx) => SizedBox(height: 520, child: _CommentsSheet(item: item)),
  );
}

class _CommentsSheet extends ConsumerStatefulWidget {
  const _CommentsSheet({required this.item});

  final Map<String, dynamic> item;

  @override
  ConsumerState<_CommentsSheet> createState() => _CommentsSheetState();
}

class _CommentsSheetState extends ConsumerState<_CommentsSheet> {
  final List<Map<String, dynamic>> _comments = [];
  int _page = 0;
  bool _loading = false;
  bool _end = false;
  String? _error;

  /// 已展开楼中楼的评论 id 集合（默认折叠，避免刷屏）。
  final Set<String> _expanded = {};

  @override
  void initState() {
    super.initState();
    _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || _end) return;
    setState(() => _loading = true);
    final next = _page + 1;
    try {
      final res = await ref
          .read(playerActionsProvider)
          .fetchMusicComments(widget.item, page: next);
      if (!mounted) return;
      setState(() {
        _page = next;
        _loading = false;
        // 以插件给的 isEnd 为准；空页也算结束，避免无意义地继续翻页。
        if (res.isEnd || res.data.isEmpty) _end = true;
        _comments.addAll(res.data);
        if (res.data.isEmpty && _comments.isEmpty) _error = '暂无评论';
      });
    } catch (e) {
      // 失败必须复位 loading，否则「加载更多」会一直转圈。
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '加载评论失败: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          child: Row(
            children: [
              Text(
                _comments.isEmpty ? '评论' : '全部评论',
                style: const TextStyle(
                  fontSize: AppText.rowTitle,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              if (_comments.isNotEmpty)
                Text(
                  '${_comments.length}',
                  style: TextStyle(
                    fontSize: AppText.compact,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: _comments.isEmpty
              ? Center(
                  child: _loading
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(
                          _error ?? '暂无评论',
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                )
              : ListView.builder(
                  itemCount: _comments.length + 1,
                  itemBuilder: (context, index) {
                    if (index == _comments.length) return _buildFooter();
                    final comment = _comments[index];
                    final id = '${comment['id'] ?? index}';
                    return _CommentTile(
                      comment: comment,
                      expanded: _expanded.contains(id),
                      onToggleReplies: () => setState(() {
                        if (!_expanded.remove(id)) _expanded.add(id);
                      }),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFooter() {
    if (_end) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        child: Center(
          child: Text(
            _comments.isEmpty ? '' : '没有更多评论了',
            style: TextStyle(
              fontSize: AppText.compact,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Center(
        child: _loading
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : TextButton(
                onPressed: _loadMore,
                child: const Text('查看更多评论'),
              ),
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

  final Map<String, dynamic> comment;
  final bool expanded;
  final VoidCallback onToggleReplies;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final author = commentAuthor(comment);
    final body = commentBody(comment);
    final avatar = commentAvatar(comment);
    final location = commentLocation(comment);
    final time = commentTimeText(
      comment['createAt'] ?? comment['createdAt'] ?? comment['time'],
    );
    final likes = commentLikeCount(comment);
    final replies = commentReplies(comment);
    final replyCount = commentReplyCount(comment);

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
          _Avatar(url: avatar),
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

  final List<Map<String, dynamic>> replies;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (!expanded) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onToggle,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: 5,
          ),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(6),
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
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final reply in replies)
          Container(
            margin: const EdgeInsets.only(top: 6),
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(6),
            ),
            child: RichText(
              text: TextSpan(
                style: const TextStyle(
                  fontSize: AppText.rowSubtitle,
                  height: 1.4,
                  color: null,
                ),
                children: [
                  TextSpan(
                    text: '${commentAuthor(reply)}：',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  TextSpan(
                    text: commentBody(reply),
                    style: TextStyle(color: scheme.onSurface),
                  ),
                ],
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: GestureDetector(
            onTap: onToggle,
            behavior: HitTestBehavior.opaque,
            child: Text(
              '收起',
              style: TextStyle(fontSize: AppText.compact, color: scheme.primary),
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
