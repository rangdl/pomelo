import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/widgets/adaptive_dialog.dart';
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
    if (items.isEmpty) return const Center(child: Text('队列为空'));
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
              onPressed: () {
                ref.read(playQueueProvider.notifier).clear();
                ref.read(audioPlayerProvider).stop();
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
              ref.read(audioPlayerProvider).updateQueueIndex(queue.index);
            },
            itemBuilder: (context, i) {
              final it = items[i];
              final current = i == index;
              return ListTile(
                key: ValueKey('${it.identity ?? it.id}:$i'),
                selected: current,
                leading: current
                    ? const Icon(Icons.volume_up_rounded)
                    : Text('${i + 1}'),
                title: Text(
                  it.title.isEmpty ? '未知' : it.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  it.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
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
                      child: const Padding(
                        padding: EdgeInsets.only(left: 8),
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
      ref.read(audioPlayerProvider).stop();
      return;
    }
    if (wasCurrent) {
      Navigator.pop(context);
      ref.read(playerActionsProvider).safePlay(updated[newIndex]);
    }
  }
}

/// 打开播放队列：宽屏右侧面板，其余底部弹层。
void showPlayQueue(BuildContext context) {
  if (context.windowClass == WindowClass.expanded) {
    showRightPanel<void>(
      context: context,
      title: '播放队列',
      body: (_) => const QueuePanel(),
    );
    return;
  }
  showAppModal<void>(
    context: context,
    title: '播放队列',
    isScrollControlled: true,
    body: (_) => const SizedBox(height: 460, child: QueuePanel()),
  );
}
