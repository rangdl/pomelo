import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../plugins/presentation/library_providers.dart';
import '../presentation/playback_providers.dart';
import 'queue_library_linker.dart';

/// 队列操作：列表播放、随机播放、入队、下一首播放与媒体库关联。
///
/// 只负责维护队列并调用编排层的 [safePlay]；真正取链与播放由
/// `PlaybackOrchestrator` 完成。
class QueueController {
  QueueController(this.ref, {required this.safePlay});

  final Ref ref;
  final Future<void> Function(Track item, {bool auto}) safePlay;

  /// 从列表的某一首开始播放：替换队列并定位。
  Future<void> playFromList(List<Track> items, int index) async {
    if (items.isEmpty) return;
    final linked = await _linkQueueItems(items);
    final queue = ref.read(playQueueProvider.notifier);
    queue.setAll(linked, index: index);
    try {
      await safePlay(linked[index.clamp(0, linked.length - 1)]);
    } catch (_) {
      // 错误已在 playItem 内提示，这里吞掉避免 UI 抛未捕获异常。
    }
  }

  /// 播放全部：替换队列并从第一首开始。
  Future<void> playAll(List<Track> items) => playFromList(items, 0);

  /// 随机播放：打乱后从第一首开始。
  Future<void> shufflePlay(List<Track> items) async {
    if (items.isEmpty) return;
    final linked = await _linkQueueItems(items);
    final queue = ref.read(playQueueProvider.notifier);
    queue.setAll(linked);
    queue.shuffle();
    final shuffled = ref.read(playQueueProvider);
    if (shuffled.isEmpty) return;
    // shuffle() 会保持「原来正在播放的那首」的索引，但这里要播的是打乱后的
    // 第一首。不对齐索引的话，队列高亮与 skip 的起点都会错位。
    queue.jumpTo(0);
    await safePlay(shuffled.first);
  }

  /// 加入队列末尾（不打断当前播放）。
  void enqueue(List<Track> items) {
    if (items.isEmpty) return;
    ref.read(playQueueProvider.notifier).appendAll(items);
    unawaited(_linkAppended(items));
    _toast('已加入播放队列（${items.length} 首）');
  }

  /// 设为下一首播放。
  void playNext(List<Track> items) {
    if (items.isEmpty) return;
    ref.read(playQueueProvider.notifier).insertNext(items);
    unawaited(_linkAppended(items));
    _toast(items.length > 1 ? '已将 ${items.length} 首设为下一首播放' : '已设为下一首播放');
  }

  /// 入队后异步关联媒体库，命中则替换队列项。
  Future<void> _linkAppended(List<Track> items) async {
    final linked = await _linkQueueItems(items);
    if (linked.isEmpty) return;
    final identities = {for (final t in items) t.identity};
    ref.read(playQueueProvider.notifier).replaceWhere(
      (queued) => queued.id == null && identities.contains(queued.identity),
      (queued) {
        final hit = linked.where((t) => t.identity == queued.identity);
        return hit.isEmpty ? queued : hit.first;
      },
    );
  }

  /// 入队时关联媒体库（只查不写）。
  Future<List<Track>> _linkQueueItems(List<Track> items) async {
    try {
      final repo = await ref.read(trackLibraryRepositoryProvider.future);
      return await QueueLibraryLinker(repo).link(items);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '队列关联媒体库失败，保留原曲目',
        fields: {'kind': describeError(e)},
      );
      return items;
    }
  }

  void _toast(String message) {
    TopToast.info(message);
  }
}
