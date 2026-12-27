import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/library_task_result.dart';

/// 「边听边存归档」结果在任务列表里的固定 key。
const String kArchiveTaskKey = 'archive';

/// 本地库后台任务（文件源扫描 / 边听边存归档）的结果列表。
///
/// 只保留本次会话内的结果：同一文件源重扫会覆盖旧结果（按 [key]），
/// 归档结果则累加到同一条里。结果页从这里读，Toast 点击时也传同一条。
class LibraryTaskResultsNotifier extends Notifier<List<LibraryTaskResult>> {
  /// 失败列表上限：异常场景（如整个目录读失败）不至于让内存无限增长。
  static const int maxFailures = 100;

  @override
  List<LibraryTaskResult> build() => const <LibraryTaskResult>[];

  /// 记录一次扫描结果：同 [LibraryTaskResult.key] 的旧结果被替换并置顶。
  void recordScan(LibraryTaskResult result) {
    state = [result, ...state.where((r) => r.key != result.key)];
  }

  /// 记录一次归档结果：累加到「边听边存归档」那一条里。
  void recordArchive(ArchiveTaskEvent event) {
    final current = state.where((r) => r.key == kArchiveTaskKey).firstOrNull;
    final failures = <LibraryTaskFailure>[
      if (current != null) ...current.failures,
      if (!event.succeeded)
        LibraryTaskFailure(
          path: event.path,
          message: event.title.isEmpty
              ? (event.error ?? '归档失败')
              : '${event.title}：${event.error ?? '归档失败'}',
        ),
    ];
    final trimmed = failures.length > maxFailures
        ? failures.sublist(failures.length - maxFailures)
        : failures;
    final next = LibraryTaskResult(
      kind: LibraryTaskKind.archive,
      key: kArchiveTaskKey,
      title: '边听边存归档',
      successCount: (current?.successCount ?? 0) + (event.succeeded ? 1 : 0),
      failures: trimmed,
      finishedAt: DateTime.now().millisecondsSinceEpoch,
    );
    state = [next, ...state.where((r) => r.key != kArchiveTaskKey)];
  }

  /// 清空全部结果记录。
  void clear() => state = const <LibraryTaskResult>[];
}

final libraryTaskResultsProvider =
    NotifierProvider<LibraryTaskResultsNotifier, List<LibraryTaskResult>>(
      LibraryTaskResultsNotifier.new,
    );
