import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/presentation/playlist_picker.dart';
import '../application/player_actions.dart';
import 'playback_providers.dart';

/// 播放队列内容：桌面端放进右侧面板，移动端放进底部弹层。
///
/// 从 player_screen 拆出：这里只有「队列怎么增删排序」，
/// 不关心它被摆在哪个容器里。
class QueuePanel extends ConsumerWidget {
  const QueuePanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(playQueueProvider);
    final index = ref.read(playQueueProvider.notifier).index;
    if (items.isEmpty) {
      return const EmptyState(
        icon: Icons.queue_music_rounded,
        title: '队列为空',
        message: '从列表点歌后会自动加入播放队列。',
      );
    }
    return Column(
      children: [
        Row(
          children: [
            Text(
              '共 ${items.length} 首',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () => showSaveQueueAsPlaylist(context, ref, items),
              icon: const Icon(Icons.playlist_add_rounded, size: 18),
              label: const Text('存为歌单'),
            ),
            TextButton.icon(
              onPressed: () {
                ref.read(playQueueProvider.notifier).clear();
                ref.read(playbackOutputProvider).stop();
                Navigator.pop(context);
              },
              icon: const Icon(Icons.delete_sweep_rounded, size: 18),
              label: const Text('清空'),
            ),
          ],
        ),
        Expanded(
          child: ReorderableListView.builder(
            itemCount: items.length,
            // 列表头的 to 已是「移除后」的位置。
            onReorderItem: (from, to) {
              final queue = ref.read(playQueueProvider.notifier);
              queue.move(from, to);
              ref.read(playbackOutputProvider).updateQueueIndex(queue.index);
            },
            itemBuilder: (context, i) {
              final it = items[i];
              final current = i == index;
              return TrackTile(
                key: ValueKey('${it.identity}:$i'),
                item: it,
                isPlaying: current,
                onTap: () {
                  Navigator.pop(context);
                  ref.read(playQueueProvider.notifier).jumpTo(i);
                  ref.read(playerActionsProvider).safePlay(it);
                },
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '从队列移除',
                      icon: const Icon(Icons.close_rounded, size: 20),
                      onPressed: () => _removeAt(context, ref, i, index),
                    ),
                    // 桌面端用鼠标也能直接拖动排序。
                    ReorderableDragStartListener(
                      index: i,
                      child: Padding(
                        padding: const EdgeInsets.only(left: AppSpacing.sm),
                        child: Icon(Icons.drag_handle_rounded, size: 20),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  void _removeAt(BuildContext context, WidgetRef ref, int i, int current) {
    final wasCurrent = i == current;
    final newIndex = ref.read(playQueueProvider.notifier).removeAt(i);
    final updated = ref.read(playQueueProvider);
    if (updated.isEmpty) {
      Navigator.pop(context);
      ref.read(playbackOutputProvider).stop();
      return;
    }
    if (wasCurrent) {
      Navigator.pop(context);
      ref.read(playerActionsProvider).safePlay(updated[newIndex]);
    }
  }
}

/// 打开播放队列：由 `showAppPanel` 按 `DeviceTier` 分流（桌面右侧面板、
/// 移动端底部 sheet、tv 居中对话框），调用方不再自行判断。
///
/// 移动端用 `maxHeightFactor` 封顶（内容再长也不撑满整屏，内部滚动），
/// 桌面右侧面板仍按规范铺满高度。
void showPlayQueue(BuildContext context) {
  showAppPanel<void>(
    context: context,
    title: '播放队列',
    maxHeightFactor: AppLayout.mobileListSheetHeightFactor,
    body: (_) => const QueuePanel(),
  );
}
