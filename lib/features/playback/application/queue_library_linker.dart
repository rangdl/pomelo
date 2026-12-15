import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../library/data/track_library_repository.dart';

/// 播放队列 ↔ 本地媒体库的关联。
///
/// 入队时只**查**媒体库：命中则用媒体库实体替换队列项（字段以媒体库为准，
/// `Track.id` 为本地 `tracks.id`）；未命中保留原曲目（`Track.id == null`），
/// 等播放时入库。
class QueueLibraryLinker {
  QueueLibraryLinker(this.repo);

  final TrackLibraryRepository repo;

  /// 批量关联：按曲目的来源 identity 查本地媒体库。
  ///
  /// 返回与 [items] 等长的列表，命中项为媒体库实体，未命中项原样返回。
  Future<List<Track>> link(List<Track> items) async {
    if (items.isEmpty) return items;
    final out = <Track>[];
    for (final item in items) {
      if (item.id != null) {
        out.add(item);
        continue;
      }
      final source = item.primarySource;
      if (source == null) {
        out.add(item);
        continue;
      }
      try {
        final id = await repo.findTrackIdBySource(source);
        if (id == null) {
          out.add(item);
          continue;
        }
        final track = await repo.loadTrack(id);
        out.add(track ?? item);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '队列关联媒体库失败，保留原曲目',
          fields: {'kind': describeError(e)},
        );
        out.add(item);
      }
    }
    return out;
  }

  /// 播放时入库：曲目尚未关联媒体库则保存，返回媒体库实体；已关联直接返回。
  Future<Track?> ensureSaved(Track item) async {
    if (item.id != null) return item;
    if (item.primarySource == null) return null;
    try {
      final saved = await repo.save(item);
      return saved.track;
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '播放入库失败，继续播放未入库曲目',
        fields: {'kind': describeError(e)},
      );
      return null;
    }
  }
}
