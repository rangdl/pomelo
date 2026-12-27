import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/storage/json_file_store.dart';
import '../domain/download_task.dart';

/// 已下载记录的持久化（JSON 文件，应用私有目录）。
///
/// 只存「归档入库完成」的曲目；进行中的队列不跨进程恢复（重启后残片由
/// 下载目录自行覆盖/续传）。
class DownloadRecordStore {
  DownloadRecordStore({Future<File> Function()? resolveFile})
    : _resolveFile = resolveFile ?? _defaultFile;

  final Future<File> Function() _resolveFile;

  static Future<File> _defaultFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}downloads.json');
  }

  /// 读取已下载列表；文件缺失或损坏时返回空列表。
  Future<List<DownloadedTrack>> load() async {
    try {
      final store = JsonFileStore(await _resolveFile());
      final raw = await store.read();
      if (raw is! List) return const <DownloadedTrack>[];
      return [for (final item in raw) ?DownloadedTrack.fromJson(item)];
    } catch (_) {
      return const <DownloadedTrack>[];
    }
  }

  Future<void> save(List<DownloadedTrack> records) async {
    final store = JsonFileStore(await _resolveFile());
    await store.write([for (final r in records) r.toJson()]);
  }
}
