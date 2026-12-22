import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';

/// 来源适配层产出的统一入参：插件与文件源都归一成它，再交给入库管线。
///
/// 设计约束（`docs/local-library-model-refactor.md` §3.1）：
/// - 不产生播放链接；
/// - 不携带插件契约字段（插件原始条目只在 `pluginPayload` 里原样透传给 compat）；
/// - 与来源类型无关的展示字段直接使用宿主 [Track] 的字段语义。
class LibraryItem {
  const LibraryItem({
    required this.originKind,
    required this.title,
    this.artists = const <String>[],
    this.album,
    this.albumArtist,
    this.genres = const <String>[],
    this.year,
    this.trackNo,
    this.discNo,
    this.duration,
    this.composer,
    this.lyricist,
    this.artworkUrl,
    this.artworkHash,
    this.audio,
    this.qualityScore = 0,
    this.versionTag = '',
    this.pluginId,
    this.sourceKey,
    this.externalId,
    this.pluginPayload,
    this.fileSourceId,
    this.fileId,
    this.filePath,
    this.startMs = 0,
    this.endMs,
    this.cuePath,
    this.embeddedLyric,
    this.albumIdHint,
  });

  /// 来源类型：`plugin` / `file`。
  final String originKind;

  /// 歌名。
  final String title;

  /// 歌手列表。
  final List<String> artists;

  /// 专辑名。
  final String? album;

  /// 专辑艺人（`album_artist` 角色）；为空时回落主歌手。
  final String? albumArtist;

  /// 流派列表。
  final List<String> genres;

  /// 发行年份。
  final int? year;

  /// 专辑内曲目序号。
  final int? trackNo;

  /// 碟号。
  final int? discNo;

  /// 时长。
  final Duration? duration;

  /// 作曲。
  final String? composer;

  /// 作词。
  final String? lyricist;

  /// 封面地址（插件/服务器/文件源给出的 URL 或路径）。
  final String? artworkUrl;

  /// 封面内容哈希（文件内嵌封面或已下载封面）；未知时由 URL 派生占位。
  final String? artworkHash;

  /// 音频属性（文件源解析得到；插件来源通常为空）。
  final AudioProps? audio;

  /// 选源评分（无损 / 码率 / 采样率 / 位深推导）。
  final int qualityScore;

  /// 版本标记（live / remaster / remix 等）。
  final String versionTag;

  // ---- 插件来源 ----

  /// 来源插件 id。
  final String? pluginId;

  /// 音源 key（多源插件）。
  final String? sourceKey;

  /// 插件条目 id。
  final String? externalId;

  /// 插件原始条目（JSON 字符串，仅 compat 写入与还原）。
  final String? pluginPayload;

  // ---- 文件来源 ----

  /// 文件源 id（`file_sources.id`）。
  final int? fileSourceId;

  /// 文件行 id（`files.id`）。
  final int? fileId;

  /// 相对根目录的路径（`origin_key = 'file:<fileSourceId>:<path>'`）。
  final String? filePath;

  /// CUE 分轨起始毫秒。
  final int startMs;

  /// CUE 分轨结束毫秒。
  final int? endMs;

  /// CUE 路径。
  final String? cuePath;

  /// 文件内嵌歌词（文件源解析得到）。
  final String? embeddedLyric;

  /// 插件侧的专辑标识（媒体服务器插件返回的专辑 id，用于取封面/归并）。
  final String? albumIdHint;

  bool get isFileSource => originKind == kOriginKindFile;

  /// 生成入库用的宿主 [Track]（只带一条来源）。
  ///
  /// 这是入库管线的唯一入口模型：`TrackLibraryRepository.save` 接收它。
  Track toTrack() {
    final source = TrackSource(
      id: isFileSource ? (filePath ?? '') : (externalId ?? ''),
      pluginId: isFileSource ? null : pluginId,
      sourceKey: isFileSource ? null : sourceKey,
      raw: const <String, Object?>{},
      originKind: originKind,
      fileSourceId: fileSourceId,
      fileId: fileId,
      filePath: isFileSource ? filePath : null,
      originKey: isFileSource ? _fileOriginKey() : _pluginOriginKey(),
      startMs: startMs,
      endMs: endMs,
      cuePath: cuePath,
      qualityScore: qualityScore,
      priority: 0,
    );
    return Track(
      title: title,
      artists: artists,
      album: album ?? '',
      artwork: artworkUrl ?? '',
      duration: duration,
      genre: genres.isEmpty ? '' : genres.first,
      releaseDate: year == null ? '' : '$year',
      trackSources: [source],
      trackNo: trackNo,
      discNo: discNo,
      year: year,
      composer: composer,
      lyricist: lyricist,
    );
  }

  String _pluginOriginKey() {
    final id = externalId ?? '';
    final key = sourceKey;
    if (key != null && key.isNotEmpty) return '$key:$id';
    final plugin = pluginId ?? '';
    if (plugin.isNotEmpty) return '$plugin:$id';
    return id;
  }

  /// 文件来源的 origin_key：带 fileSourceId 时为 `file:<fileSourceId>:<path>`，
  /// 跨文件源的同路径文件互不冲突；fileSourceId 为空时回退旧格式 `file:<path>`。
  String _fileOriginKey() {
    final path = filePath ?? '';
    final sourceId = fileSourceId;
    return sourceId == null ? 'file:$path' : 'file:$sourceId:$path';
  }

  /// 插件来源的 identity（与 `TrackSource.identity` 一致）。
  String get identity {
    if (isFileSource) {
      final base = _fileOriginKey();
      return (startMs > 0 || (cuePath ?? '').isNotEmpty)
          ? '$base#$startMs'
          : base;
    }
    return _pluginOriginKey();
  }
}

/// 音频属性（文件源解析得到，序列化到 `files.audio_json`）。
class AudioProps {
  const AudioProps({
    this.codec,
    this.sampleRate,
    this.bitDepth,
    this.channels,
    this.bitrateKbps,
    this.durationMs,
  });

  final String? codec;
  final int? sampleRate;
  final int? bitDepth;
  final int? channels;
  final int? bitrateKbps;
  final int? durationMs;

  /// 由属性推导选源评分：无损 > 高码率 > 低码率；采样率/位深越高分越高。
  int get qualityScore {
    var score = 0;
    final kbps = bitrateKbps ?? 0;
    final lossless =
        (codec ?? '').toLowerCase().contains('flac') ||
        (codec ?? '').toLowerCase().contains('ape') ||
        (codec ?? '').toLowerCase().contains('wav') ||
        (codec ?? '').toLowerCase().contains('alac') ||
        (bitDepth ?? 0) >= 16 && kbps >= 900;
    if (lossless) {
      score = 300;
    } else if (kbps >= 320) {
      score = 200;
    } else if (kbps >= 192) {
      score = 150;
    } else if (kbps >= 128) {
      score = 100;
    } else if (kbps > 0) {
      score = 50;
    }
    final sr = sampleRate ?? 0;
    if (sr >= 192000) {
      score += 40;
    } else if (sr >= 96000) {
      score += 30;
    } else if (sr >= 48000) {
      score += 10;
    }
    if ((bitDepth ?? 0) >= 24) score += 20;
    return score;
  }

  Map<String, dynamic> toJson() => {
    if (codec != null) 'codec': codec,
    if (sampleRate != null) 'sampleRate': sampleRate,
    if (bitDepth != null) 'bitDepth': bitDepth,
    if (channels != null) 'channels': channels,
    if (bitrateKbps != null) 'bitrateKbps': bitrateKbps,
    if (durationMs != null) 'durationMs': durationMs,
  };

  static AudioProps? fromJson(Object? raw) {
    if (raw is! Map) return null;
    int? intOf(Object? v) =>
        v is int ? v : (v is num ? v.round() : int.tryParse('${v ?? ''}'));
    final codec = raw['codec'];
    return AudioProps(
      codec: codec is String && codec.trim().isNotEmpty ? codec.trim() : null,
      sampleRate: intOf(raw['sampleRate']),
      bitDepth: intOf(raw['bitDepth']),
      channels: intOf(raw['channels']),
      bitrateKbps: intOf(raw['bitrateKbps']),
      durationMs: intOf(raw['durationMs']),
    );
  }
}
