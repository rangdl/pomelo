import '../../../shared/models/track.dart';
import '../../../shared/settings/audio_quality.dart';

/// 下载完成并归档入库后的产物。
class DownloadArtifact {
  const DownloadArtifact({
    this.trackId,
    required this.filePath,
    required this.sizeBytes,
  });

  /// 媒体库曲目 id（归档后拿到）。
  final int? trackId;

  /// 归档后的本地文件路径。
  final String filePath;

  /// 下载的总字节数。
  final int sizeBytes;
}

/// 下载失败（可读原因 + 是否值得自动重试）。
class DownloadFailure implements Exception {
  const DownloadFailure(this.message, {this.retryable = true});

  final String message;
  final bool retryable;

  @override
  String toString() => message;
}

/// 下载被暂停或取消。
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => '下载已取消';
}

/// 下载执行器：负责真正的拉取与归档入库。
///
/// 由 data 层实现（复用 [MediaProxyServer] 取链 + [LocalArchiveService]
/// 归档）；控制器只依赖本接口，方便单测注入假实现验证队列状态机。
abstract interface class DownloadEngine {
  /// 下载一首曲目并走现有归档逻辑入库。
  ///
  /// [isCancelled] 为真时应尽快停止并抛 [DownloadCancelledException]
  /// （残片保留供续传）；其它失败抛 [DownloadFailure]。
  Future<DownloadArtifact> download({
    required String cacheKey,
    required String cacheId,
    required Track track,
    required AudioQuality quality,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  });

  /// 丢弃未完成的临时文件（取消下载时调用）。
  Future<void> discardPartial(String cacheId);

  /// 删除磁盘上的归档文件（失败忽略）。
  Future<void> deleteFile(String path);

  /// 从媒体库移除该曲目的本地来源（无其它来源时删曲目），返回是否删了曲目。
  Future<bool> removeLocalSource(int trackId, {String? filePath});
}
