import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../data/database.dart';
import 'playlist_providers.dart';

/// 「加入歌单」弹层里代表「新建歌单」的哨兵值（真实歌单 id 从 1 开始）。
const int _kCreateNewPlaylist = -1;

/// 歌单名称输入弹层（新建 / 重命名共用）。返回去掉首尾空白的名称，取消返回 null。
///
/// 控制器由 [_PlaylistNamePrompt] 的 State 持有：弹层关闭动画期间 TextField
/// 仍会重建，在 showAppModal 返回后立刻 dispose 会抛
/// "A TextEditingController was used after being disposed"（见 docs/pitfalls.md）。
Future<String?> showPlaylistNamePrompt(
  BuildContext context, {
  required String title,
  String initial = '',
  String confirmLabel = '确定',
}) {
  return showAppModal<String>(
    context: context,
    title: title,
    body: (_) =>
        _PlaylistNamePrompt(initial: initial, confirmLabel: confirmLabel),
  );
}

class _PlaylistNamePrompt extends StatefulWidget {
  const _PlaylistNamePrompt({
    required this.initial,
    required this.confirmLabel,
  });

  final String initial;
  final String confirmLabel;

  @override
  State<_PlaylistNamePrompt> createState() => _PlaylistNamePromptState();
}

class _PlaylistNamePromptState extends State<_PlaylistNamePrompt> {
  late final TextEditingController _controller;
  bool _showError = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      setState(() => _showError = true);
      return;
    }
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _controller,
          autofocus: true,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _submit(),
          decoration: InputDecoration(
            hintText: '歌单名称',
            errorText: _showError ? '请输入歌单名称' : null,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            const SizedBox(width: AppSpacing.sm),
            FilledButton(onPressed: _submit, child: Text(widget.confirmLabel)),
          ],
        ),
      ],
    );
  }
}

/// 新建歌单：输入名称 → 创建 → 返回新歌单 id（取消 / 失败返回 null）。
Future<int?> createPlaylistFlow(BuildContext context, WidgetRef ref) async {
  final name = await showPlaylistNamePrompt(
    context,
    title: '新建歌单',
    confirmLabel: '创建',
  );
  if (name == null || !context.mounted) return null;
  try {
    return await ref.read(playlistsProvider.notifier).create(name);
  } catch (e) {
    TopToast.error('新建歌单失败: $e');
    return null;
  }
}

/// 选择歌单（或新建后选择），返回歌单 id；取消返回 null。
///
/// 单选列表统一走 [showSelectionSheet]（移动端底部弹层 / 桌面居中对话框），
/// 「新建歌单…」作为列表最后一项，选中后接着输入名称并创建。
Future<int?> pickPlaylistOrCreate(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  String? description,
}) async {
  final List<PlaylistRow> playlists;
  try {
    playlists = await ref.read(playlistsProvider.future);
  } catch (e) {
    TopToast.error('读取歌单失败: $e');
    return null;
  }
  if (!context.mounted) return null;
  final picked = await showSelectionSheet<int>(
    context: context,
    title: title,
    description: description,
    options: [
      // 智能歌单是动态求值结果，不允许手动加曲。
      for (final playlist in playlists.where((p) => p.kind != 'smart'))
        SelectionOption<int>(
          value: playlist.id,
          label: playlist.name.isEmpty ? '未命名歌单' : playlist.name,
          icon: Icons.queue_music_rounded,
        ),
      const SelectionOption<int>(
        value: _kCreateNewPlaylist,
        label: '新建歌单…',
        icon: Icons.add_rounded,
      ),
    ],
  );
  if (picked == null || !context.mounted) return null;
  if (picked != _kCreateNewPlaylist) return picked;
  return createPlaylistFlow(context, ref);
}

/// 把一首歌加入歌单：选歌单（可新建）→ 入库（未入库时）→ 追加到歌单。
Future<void> showAddToPlaylistSheet(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  final playlistId = await pickPlaylistOrCreate(
    context,
    ref,
    title: '加入歌单',
    description: track.title.isEmpty ? null : track.title,
  );
  if (playlistId == null) return;
  try {
    final result = await ref.read(playlistActionsProvider).addTracks(
      playlistId,
      [track],
    );
    if (result.added > 0) {
      TopToast.success('已加入歌单');
    } else if (result.duplicate > 0) {
      TopToast.info('该曲目已在歌单里');
    } else {
      TopToast.error('该曲目无法加入歌单');
    }
  } catch (e) {
    TopToast.error('加入歌单失败: $e');
  }
}

/// 队列面板「存为歌单」：把当前队列全部曲目存入所选歌单。
Future<void> showSaveQueueAsPlaylist(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
) async {
  if (tracks.isEmpty) return;
  final playlistId = await pickPlaylistOrCreate(
    context,
    ref,
    title: '存为歌单',
    description: '共 ${tracks.length} 首',
  );
  if (playlistId == null) return;
  try {
    final result = await ref
        .read(playlistActionsProvider)
        .addTracks(playlistId, tracks);
    if (result.added > 0) {
      final failed = result.failed > 0 ? '，${result.failed} 首无法加入' : '';
      TopToast.success('已存为歌单，新增 ${result.added} 首$failed');
    } else if (result.duplicate > 0) {
      TopToast.info('队列曲目已在歌单里');
    } else {
      TopToast.error('队列曲目无法加入歌单');
    }
  } catch (e) {
    TopToast.error('存为歌单失败: $e');
  }
}
