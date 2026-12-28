import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/ui/duration_fmt.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/player_actions.dart';
import '../../plugins/presentation/track_more.dart';
import '../application/download_controller.dart';
import '../domain/download_task.dart';

/// 离线下载管理页：下载队列（进度 / 暂停 / 继续 / 重试 / 取消）与已下载列表。
class DownloadsScreen extends ConsumerWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(downloadControllerProvider);
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('离线下载')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            if (state.tasks.isNotEmpty) ...[
              SectionHeader('下载队列（${state.tasks.length}）'),
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final task in state.tasks)
                    _TaskTile(
                      key: ValueKey('download-task-${task.cacheKey}'),
                      task: task,
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.xl),
            ],
            SectionHeader('已下载（${state.downloaded.length}）'),
            if (state.downloaded.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
                child: Center(
                  child: Text(
                    '还没有已下载的曲目',
                    style: TextStyle(color: scheme.onSurfaceVariant),
                  ),
                ),
              )
            else
              GroupCard(
                dividerIndent: AppSpacing.dividerIndentTrack,
                children: [
                  for (final record in state.downloaded)
                    _DownloadedTile(
                      key: ValueKey('downloaded-${record.cacheKey}'),
                      record: record,
                    ),
                ],
              ),
            const SizedBox(height: AppSpacing.xl),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Text(
                '下载完成的曲目会归档进本地音乐库；删除时可选择是否同时删除磁盘文件。',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TaskTile extends ConsumerWidget {
  const _TaskTile({super.key, required this.task});

  final DownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final notifier = ref.read(downloadControllerProvider.notifier);
    final progress = task.progress;
    final status = switch (task.status) {
      DownloadStatus.queued => '等待下载',
      DownloadStatus.downloading =>
        task.totalBytes != null
            ? '下载中 ${((progress ?? 0) * 100).round()}%'
                  '（${formatBytes(task.receivedBytes)} / '
                  '${formatBytes(task.totalBytes!)}）'
            : '下载中 ${formatBytes(task.receivedBytes)}',
      DownloadStatus.paused =>
        progress == null ? '已暂停' : '已暂停 ${((progress) * 100).round()}%',
      DownloadStatus.failed => task.error ?? '下载失败',
    };
    final title = task.track.title.isEmpty ? '未知歌曲' : task.track.title;
    final artist = task.track.artist;

    return ListTile(
      leading: SizedBox(
        width: 40,
        height: 40,
        child: task.status == DownloadStatus.downloading
            ? Padding(
                padding: const EdgeInsets.all(8),
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  value: progress,
                ),
              )
            : Icon(
                task.status == DownloadStatus.paused
                    ? Icons.pause_circle_outline_rounded
                    : task.status == DownloadStatus.failed
                    ? Icons.error_outline_rounded
                    : Icons.schedule_rounded,
                color: task.status == DownloadStatus.failed
                    ? scheme.error
                    : scheme.onSurfaceVariant,
              ),
      ),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: AppText.rowTitle,
        ),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            artist.isEmpty ? status : '$artist · $status',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppText.rowSubtitle,
              color: task.status == DownloadStatus.failed
                  ? scheme.error
                  : scheme.onSurfaceVariant,
            ),
          ),
          if (task.status == DownloadStatus.downloading ||
              task.status == DownloadStatus.paused)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: LinearProgressIndicator(value: progress, minHeight: 3),
            ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (task.status == DownloadStatus.downloading)
            IconButton(
              tooltip: '暂停',
              icon: const Icon(Icons.pause_rounded, size: 20),
              onPressed: () => notifier.pause(task.cacheKey),
            ),
          if (task.status == DownloadStatus.paused)
            IconButton(
              tooltip: '继续',
              icon: const Icon(Icons.play_arrow_rounded, size: 20),
              onPressed: () => notifier.resume(task.cacheKey),
            ),
          if (task.status == DownloadStatus.failed)
            IconButton(
              tooltip: '重试',
              icon: const Icon(Icons.refresh_rounded, size: 20),
              onPressed: () => notifier.retry(task.cacheKey),
            ),
          IconButton(
            tooltip: '取消',
            icon: const Icon(Icons.close_rounded, size: 20),
            onPressed: () => notifier.cancel(task.cacheKey),
          ),
        ],
      ),
    );
  }
}

class _DownloadedTile extends ConsumerWidget {
  const _DownloadedTile({super.key, required this.record});

  final DownloadedTrack record;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = Theme.of(context).colorScheme;
    final meta = [
      if (record.artist.isNotEmpty) record.artist,
      record.quality.label,
      formatBytes(record.sizeBytes),
    ].join(' · ');
    final duration = record.durationMs;
    return ListTile(
      leading: ClipRRect(
        borderRadius: AppRadius.badgeBorder,
        child: SizedBox(
          width: 40,
          height: 40,
          child: CoverImage(url: record.artwork, decodeWidth: 40, iconSize: 20),
        ),
      ),
      title: Text(
        record.title.isEmpty ? '未知歌曲' : record.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: AppText.rowTitle,
        ),
      ),
      subtitle: Text(
        duration != null && duration > 0
            ? '$meta · ${formatDuration(Duration(milliseconds: duration))}'
            : meta,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: AppText.rowSubtitle,
          color: scheme.onSurfaceVariant,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '删除',
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 20,
              color: scheme.error,
            ),
            onPressed: () => _confirmDelete(context, ref),
          ),
        ],
      ),
      onTap: () => _play(context, ref),
      onLongPress: () => showTrackContextMenu(context, ref, record.toTrack()),
    );
  }

  Future<void> _play(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(playerActionsProvider).playItem(record.toTrack());
    } catch (e) {
      if (context.mounted) TopToast.error('播放失败：$e');
    }
  }

  Future<void> _confirmDelete(BuildContext context, WidgetRef ref) async {
    final notifier = ref.read(downloadControllerProvider.notifier);
    final choice = await showAppModal<String>(
      context: context,
      title: '删除下载',
      body: (ctx) => Text(
        '将从本地音乐库移除「${record.title.isEmpty ? '未知歌曲' : record.title}」。'
        '是否同时删除磁盘上的音频文件？',
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'keep'),
          child: const Text('仅移出媒体库'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'delete'),
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(ctx).colorScheme.error,
          ),
          child: const Text('同时删除文件'),
        ),
      ],
    );
    if (choice == null) return;
    try {
      await notifier.removeDownloaded(record, deleteFile: choice == 'delete');
      TopToast.success(choice == 'delete' ? '已删除下载与文件' : '已移出本地媒体库');
    } catch (e) {
      TopToast.error('删除失败：$e');
    }
  }
}

/// 把字节数格式化成 B / KB / MB / GB。
String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text = unit == 0
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(value >= 100 ? 0 : 1);
  return '$text ${units[unit]}';
}
