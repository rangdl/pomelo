import 'dart:async';

/// 单个音源一次搜索请求返回的一页结果。
class SourceSearchPage {
  const SourceSearchPage({required this.items, required this.isEnd});

  final List<Object> items;
  final bool isEnd;
}

/// 聚合搜索里一个音源的搜索任务。
class SourceSearchTask {
  const SourceSearchTask({
    required this.sourceId,
    required this.sourceName,
    required this.search,
  });

  /// 插件 id（结果按它归属来源）。
  final String sourceId;

  /// 展示名（失败提示里用）。
  final String sourceName;

  /// 真正发起搜索的回调；由调用方注入，便于测试替换。
  final Future<SourceSearchPage> Function() search;
}

/// 聚合搜索里一个音源的执行结果。
class SourceSearchOutcome {
  const SourceSearchOutcome({
    required this.sourceId,
    required this.sourceName,
    this.page,
    this.error,
    this.timedOut = false,
  });

  final String sourceId;
  final String sourceName;

  /// 成功时的返回页；失败为 null。
  final SourceSearchPage? page;

  /// 失败原因（超时或异常）；成功为 null。
  final Object? error;

  /// 是否因超时失败。
  final bool timedOut;

  bool get ok => error == null && page != null;
}

/// 聚合搜索同时向多少个音源发起请求的上限。
///
/// 每个插件独占一个 QuickJS Isolate + 原生引擎线程，且 worker 内的调用是
/// 串行的；同时拉起太多插件会把内存和线程数顶满。限制在 3 个既能明显快于
/// 串行，又不会把引擎打满。
const int kMaxConcurrentSourceSearches = 3;

/// 单个音源在聚合搜索里的超时上限。
///
/// 超时只把该音源标记为不可用，不拖垮其它音源的整体结果。
const Duration kSourceSearchTimeout = Duration(seconds: 15);

/// 并发执行多音源搜索，按任务顺序返回每个音源的结果。
///
/// - 并发数不超过 [maxConcurrency]；
/// - 单个音源超时（[timeout]）或抛异常只记录在该音源的结果里；
/// - 返回顺序与传入的 [tasks] 一致，保证合并结果可复现。
Future<List<SourceSearchOutcome>> runAggregateSearch(
  List<SourceSearchTask> tasks, {
  int maxConcurrency = kMaxConcurrentSourceSearches,
  Duration timeout = kSourceSearchTimeout,
}) async {
  if (tasks.isEmpty) return const [];
  final outcomes = List<SourceSearchOutcome?>.filled(tasks.length, null);
  final limit = maxConcurrency < 1 ? 1 : maxConcurrency;
  var next = 0;

  Future<void> worker() async {
    while (true) {
      final index = next;
      next += 1;
      if (index >= tasks.length) return;
      final task = tasks[index];
      try {
        final page = await task.search().timeout(timeout);
        outcomes[index] = SourceSearchOutcome(
          sourceId: task.sourceId,
          sourceName: task.sourceName,
          page: page,
        );
      } on TimeoutException {
        outcomes[index] = SourceSearchOutcome(
          sourceId: task.sourceId,
          sourceName: task.sourceName,
          error: '请求超时',
          timedOut: true,
        );
      } catch (e) {
        outcomes[index] = SourceSearchOutcome(
          sourceId: task.sourceId,
          sourceName: task.sourceName,
          error: e,
        );
      }
    }
  }

  await Future.wait([
    for (var i = 0; i < limit && i < tasks.length; i++) worker(),
  ]);
  return [for (final outcome in outcomes) outcome!];
}
