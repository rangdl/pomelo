import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../library/data/local_archive_service.dart';
import '../../library/data/track_library_repository.dart';
import '../../playback/data/media_proxy_server.dart';
import '../domain/download_engine.dart';
import '../domain/download_task.dart';

/// 下载临时文件目录（应用私有目录下的 `downloads/`，与播放缓存分开）。
Future<Directory> defaultDownloadDirectory() async {
  final root = await getApplicationSupportDirectory();
  return Directory('${root.path}${Platform.pathSeparator}downloads');
}

/// 生产实现：通过 [MediaProxyServer] 取链/拉流，再用 [LocalArchiveService]
/// 归档入库（写标签 → 移入本地音乐库 → 入库本地来源）。
class ProxyDownloadEngine implements DownloadEngine {
  ProxyDownloadEngine({
    required this.proxy,
    required this.archive,
    required this.resolveRepo,
    Future<Directory> Function()? resolveDirectory,
  }) : resolveDirectory = resolveDirectory ?? defaultDownloadDirectory;

  final MediaProxyServer proxy;
  final LocalArchiveService archive;
  final Future<TrackLibraryRepository> Function() resolveRepo;
  final Future<Directory> Function() resolveDirectory;

  File _partFile(Directory dir, String cacheId) =>
      File('${dir.path}${Platform.pathSeparator}$cacheId.part');

  @override
  Future<DownloadArtifact> download({
    required String cacheKey,
    required String cacheId,
    required Track track,
    required AudioQuality quality,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final dir = await resolveDirectory();
    await dir.create(recursive: true);
    final partFile = _partFile(dir, cacheId);
    // 去掉本地归档来源，避免取链命中本地路径（换音质重新下载场景）。
    final onlineTrack = onlineOnlyTrack(track);
    if (onlineTrack.trackSources.isEmpty) {
      throw const DownloadFailure('没有可用的在线来源', retryable: false);
    }
    var deletePart = false;
    try {
      final fetched = await proxy.downloadAudioToFile(
        cacheKey: cacheKey,
        item: onlineTrack,
        quality: quality.musicFreeValue,
        partFile: partFile,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
      // 拉取完成后的临时文件用完即删（无论归档成功与否）。
      deletePart = true;
      if (isCancelled()) throw const DownloadCancelledException();

      final outcome = await archive.archive(
        cacheKey: cacheKey,
        cacheId: cacheId,
        audioFile: fetched.file,
        contentType: fetched.contentType,
        track: onlineTrack,
        // 显式下载不受「边听边存」开关影响，也不汇入归档结果页。
        force: true,
        emitEvent: false,
      );
      if (outcome == null) {
        throw const DownloadFailure('归档入库失败');
      }
      return DownloadArtifact(
        trackId: outcome.trackId ?? track.id,
        filePath: outcome.archivedPath,
        sizeBytes: fetched.bytes,
      );
    } on DownloadFetchCancelled {
      throw const DownloadCancelledException();
    } on DownloadFetchException catch (e) {
      if (!e.retryable) deletePart = true;
      throw DownloadFailure(e.message, retryable: e.retryable);
    } finally {
      if (deletePart) {
        try {
          if (await partFile.exists()) await partFile.delete();
        } catch (_) {
          // 忽略。
        }
      }
    }
  }

  @override
  Future<void> discardPartial(String cacheId) async {
    try {
      final dir = await resolveDirectory();
      final file = _partFile(dir, cacheId);
      if (await file.exists()) await file.delete();
    } catch (e) {
      // 删不掉（典型是 Windows 上句柄未关）要留痕，否则残片会默默占着磁盘。
      AppLogger.instance.warn(
        LogModule.storage,
        '删除下载残片失败',
        fields: {'cacheId': cacheId, 'kind': describeError(e)},
        exception: e,
      );
    }
  }

  @override
  Future<void> deleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '删除已下载文件失败',
        fields: {'path': path, 'kind': describeError(e)},
        exception: e,
      );
    }
  }

  @override
  Future<bool> removeLocalSource(int trackId, {String? filePath}) async {
    final repo = await resolveRepo();
    return repo.removeLocalSources(trackId, path: filePath);
  }
}
