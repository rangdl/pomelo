/// 本地库后台任务（文件源扫描 / 边听边存归档）的结果摘要。
///
/// 任务结束（或被展开查看）时由结果页展示：成功数、跳过数与失败文件列表，
/// 取代原来只在 toast 里报个数的做法。
library;

/// 任务类型。
enum LibraryTaskKind {
  scan('扫描'),
  archive('归档');

  const LibraryTaskKind(this.label);

  final String label;
}

/// 单条失败记录：哪个文件、为什么失败。
class LibraryTaskFailure {
  const LibraryTaskFailure({required this.path, required this.message});

  /// 文件路径（相对路径或绝对路径）；空串表示不是某个具体文件的问题。
  final String path;

  /// 失败原因。
  final String message;

  /// 把扫描器拼出来的「路径: 原因」错误行拆开。
  ///
  /// 扫描器统一用 `<path>: <error>` 拼接（如 `a/b.mp3: 读取标签失败`）；
  /// 没有 `: ` 分隔时整行当作原因，不硬拆路径（Windows 盘符 `C:` 后没有空格）。
  factory LibraryTaskFailure.parse(String raw) {
    final index = raw.indexOf(': ');
    if (index <= 0) return LibraryTaskFailure(path: '', message: raw);
    return LibraryTaskFailure(
      path: raw.substring(0, index),
      message: raw.substring(index + 2),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LibraryTaskFailure &&
      other.path == path &&
      other.message == message;

  @override
  int get hashCode => Object.hash(path, message);

  @override
  String toString() => path.isEmpty ? message : '$path: $message';
}

/// 一次后台任务的结果。
class LibraryTaskResult {
  const LibraryTaskResult({
    required this.kind,
    required this.key,
    required this.title,
    required this.successCount,
    this.skippedCount = 0,
    this.failures = const <LibraryTaskFailure>[],
    this.finishedAt,
  });

  final LibraryTaskKind kind;

  /// 结果去重键：同一个 key 的结果互相覆盖（如 `scan:<fileSourceId>`）。
  final String key;

  /// 任务名（如「扫描「本地音乐」」「边听边存归档」）。
  final String title;

  /// 成功数：扫描为新增/更新入库的曲目数，归档为成功存入的曲目数。
  final int successCount;

  /// 跳过数（扫描时大小与修改时间未变、无需重读标签的文件数）。
  final int skippedCount;

  /// 失败文件列表。
  final List<LibraryTaskFailure> failures;

  /// 结束时间（毫秒时间戳）。
  final int? finishedAt;

  bool get hasFailures => failures.isNotEmpty;

  int get failureCount => failures.length;

  LibraryTaskResult copyWith({
    String? title,
    int? successCount,
    int? skippedCount,
    List<LibraryTaskFailure>? failures,
    int? finishedAt,
  }) {
    return LibraryTaskResult(
      kind: kind,
      key: key,
      title: title ?? this.title,
      successCount: successCount ?? this.successCount,
      skippedCount: skippedCount ?? this.skippedCount,
      failures: failures ?? this.failures,
      finishedAt: finishedAt ?? this.finishedAt,
    );
  }
}

/// 一次归档的结果事件（`LocalArchiveService` 在归档成功/失败时发出）。
class ArchiveTaskEvent {
  const ArchiveTaskEvent({required this.title, required this.path, this.error});

  /// 曲目标题（失败时用来定位是哪一首）。
  final String title;

  /// 归档目标路径或缓存文件路径。
  final String path;

  /// 失败原因；null 表示归档成功。
  final String? error;

  bool get succeeded => error == null;
}
