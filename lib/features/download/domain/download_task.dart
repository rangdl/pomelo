import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/settings/audio_quality.dart';

/// 下载任务状态。
enum DownloadStatus {
  /// 排队等待并发槽位。
  queued,

  /// 正在下载。
  downloading,

  /// 用户暂停（保留已下载残片，继续时 Range 续传）。
  paused,

  /// 失败（可能还在等待自动重试）。
  failed,
}

/// 一次下载任务（内存态；已完成的任务会转成 [DownloadedTrack] 持久化）。
class DownloadTask {
  const DownloadTask({
    required this.cacheKey,
    required this.track,
    required this.quality,
    this.status = DownloadStatus.queued,
    this.receivedBytes = 0,
    this.totalBytes,
    this.error,
    this.attempts = 0,
  });

  /// 任务键：曲目来源 identity + 音质（与代理缓存键同源）。
  final String cacheKey;

  /// 曲目快照（重试 / 取消时使用）。
  final Track track;

  /// 用户选择的音质档位。
  final AudioQuality quality;

  final DownloadStatus status;

  /// 已收到的字节数。
  final int receivedBytes;

  /// 上游声明的总字节数（未知时为 null）。
  final int? totalBytes;

  /// 失败原因（等待重试或最终失败时展示）。
  final String? error;

  /// 已尝试次数（自动重试用）。
  final int attempts;

  /// 是否仍在队列/进行/暂停中（未完成也未彻底失败）。
  bool get isActive =>
      status == DownloadStatus.queued ||
      status == DownloadStatus.downloading ||
      status == DownloadStatus.paused;

  /// 进度 0~1；总长未知时为 null（界面显示不确定进度条）。
  double? get progress {
    final total = totalBytes;
    if (total == null || total <= 0) return null;
    return (receivedBytes / total).clamp(0.0, 1.0);
  }

  DownloadTask copyWith({
    DownloadStatus? status,
    int? receivedBytes,
    int? totalBytes,
    String? error,
    bool clearError = false,
    int? attempts,
  }) {
    return DownloadTask(
      cacheKey: cacheKey,
      track: track,
      quality: quality,
      status: status ?? this.status,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      error: clearError ? null : (error ?? this.error),
      attempts: attempts ?? this.attempts,
    );
  }
}

/// 一条已下载记录（归档入库完成后持久化，供「已下载」页展示与删除）。
class DownloadedTrack {
  const DownloadedTrack({
    required this.cacheKey,
    required this.filePath,
    required this.title,
    required this.artists,
    required this.quality,
    required this.sizeBytes,
    required this.completedAt,
    this.trackId,
    this.album = '',
    this.artwork = '',
    this.durationMs,
  });

  /// 下载时的任务键（用于去重）。
  final String cacheKey;

  /// 本地媒体库曲目 id（归档入库后拿到）。
  final int? trackId;

  /// 归档后的本地文件绝对路径。
  final String filePath;

  final String title;
  final List<String> artists;
  final String album;
  final String artwork;
  final int? durationMs;
  final AudioQuality quality;
  final int sizeBytes;

  /// 完成时间（毫秒时间戳）。
  final int completedAt;

  /// 展示用歌手字符串。
  String get artist => artists.where((e) => e.isNotEmpty).join('、');

  /// 还原成可播放的宿主曲目（本地文件来源）。
  Track toTrack() {
    return Track(
      id: trackId,
      title: title,
      artists: artists,
      album: album,
      artwork: artwork,
      duration: durationMs == null ? null : Duration(milliseconds: durationMs!),
      trackSources: [
        TrackSource(
          id: filePath,
          pluginId: kLocalPluginId,
          originKind: kOriginKindFile,
          originKey: '$kLocalIdentityPrefix$filePath',
          filePath: filePath,
        ),
      ],
    );
  }

  Map<String, dynamic> toJson() => {
    'cacheKey': cacheKey,
    if (trackId != null) 'trackId': trackId,
    'filePath': filePath,
    'title': title,
    'artists': artists,
    if (album.isNotEmpty) 'album': album,
    if (artwork.isNotEmpty) 'artwork': artwork,
    if (durationMs != null) 'durationMs': durationMs,
    'quality': quality.name,
    'sizeBytes': sizeBytes,
    'completedAt': completedAt,
  };

  static DownloadedTrack? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final filePath = '${raw['filePath'] ?? ''}'.trim();
    if (filePath.isEmpty) return null;
    final rawArtists = raw['artists'];
    final artists = rawArtists is List
        ? [
            for (final a in rawArtists)
              if ('$a'.trim().isNotEmpty) '$a'.trim(),
          ]
        : <String>[];
    final rawId = raw['trackId'];
    return DownloadedTrack(
      cacheKey: '${raw['cacheKey'] ?? ''}',
      trackId: rawId is int ? rawId : int.tryParse('${rawId ?? ''}'),
      filePath: filePath,
      title: '${raw['title'] ?? ''}',
      artists: artists,
      album: '${raw['album'] ?? ''}',
      artwork: '${raw['artwork'] ?? ''}',
      durationMs: raw['durationMs'] is int
          ? raw['durationMs'] as int
          : int.tryParse('${raw['durationMs'] ?? ''}'),
      quality: AudioQuality.fromName('${raw['quality'] ?? ''}'),
      sizeBytes: raw['sizeBytes'] is int
          ? raw['sizeBytes'] as int
          : int.tryParse('${raw['sizeBytes'] ?? '0'}') ?? 0,
      completedAt: raw['completedAt'] is int
          ? raw['completedAt'] as int
          : int.tryParse('${raw['completedAt'] ?? '0'}') ?? 0,
    );
  }
}

/// 下载临时文件的稳定 cacheId（按任务键哈希，避免路径/非法字符）。
String downloadCacheIdOf(String cacheKey) =>
    md5.convert(utf8.encode('download:$cacheKey')).toString();

/// 曲目是否具备可在线下载的来源（非本地归档、非文件源）。
bool hasDownloadableSource(Track track) => track.trackSources.any(
  (s) =>
      !s.isFileSource &&
      (s.pluginId ?? '').isNotEmpty &&
      s.pluginId != kLocalPluginId,
);

/// 去掉本地归档来源后的曲目副本。
///
/// 取链与缓存键都基于在线来源：已下载过的曲目再换音质下载时，
/// 不能命中本地归档路径（那不是可下载的远端地址）。
Track onlineOnlyTrack(Track track) {
  final sources = track.trackSources
      .where((s) => s.pluginId != kLocalPluginId)
      .toList(growable: false);
  if (sources.length == track.trackSources.length) return track;
  return track.copyWith(trackSources: sources);
}
