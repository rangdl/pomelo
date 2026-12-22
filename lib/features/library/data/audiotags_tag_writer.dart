/// 基于 audiotags（lofty）的标签写入实现。
///
/// 放在独立文件里：`audiotags` 的 Rust 动态库只在真正写标签时才加载，
/// 测试注入假 [AudioTagWriter] 时不会碰到它。
library;

import 'dart:typed_data';

import 'package:audiotags/audiotags.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import 'audio_tag_writer.dart';

/// 把 [Track] 转成待写入的标签元数据。
///
/// 只带宿主模型里的字段；封面字节由调用方另行下载后填入。
AudioTagMetadata tagMetadataOf(
  Track track, {
  Uint8List? coverBytes,
  String? coverMimeType,
}) {
  final year = _parseYear(track.releaseDate);
  return AudioTagMetadata(
    title: track.title,
    artist: track.artist.isEmpty ? null : track.artist,
    album: track.album.isEmpty ? null : track.album,
    albumArtist: track.artists.length == 1 ? track.artists.first : null,
    year: year,
    genre: track.genre.isEmpty ? null : track.genre,
    coverBytes: coverBytes,
    coverMimeType: coverMimeType,
  );
}

int? _parseYear(String releaseDate) {
  final match = RegExp(r'(\d{4})').firstMatch(releaseDate);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  if (year == null || year < 1000 || year > 9999) return null;
  return year;
}

class AudiotagsTagWriter implements AudioTagWriter {
  const AudiotagsTagWriter();

  @override
  Future<void> write(String path, AudioTagMetadata metadata) async {
    final pictures = <Picture>[];
    final bytes = metadata.coverBytes;
    final mime = _mimeTypeOf(metadata.coverMimeType);
    if (bytes != null && bytes.isNotEmpty && mime != null) {
      pictures.add(
        Picture(
          pictureType: PictureType.coverFront,
          mimeType: mime,
          bytes: bytes,
        ),
      );
    }
    final tag = Tag(
      title: _nonEmpty(metadata.title),
      trackArtist: _nonEmpty(metadata.artist),
      album: _nonEmpty(metadata.album),
      albumArtist: _nonEmpty(metadata.albumArtist),
      year: metadata.year,
      genre: _nonEmpty(metadata.genre),
      trackNumber: metadata.trackNumber,
      lyrics: _nonEmpty(metadata.lyrics),
      pictures: pictures,
    );
    await AudioTags.write(path, tag);
  }

  static String? _nonEmpty(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  /// audiotags 只支持 png/jpeg/tiff/bmp/gif；webp 等格式不写封面，
  /// 避免整次写入失败（丢标题比丢封面更糟）。
  static MimeType? _mimeTypeOf(String? mime) {
    final lower = (mime ?? '').toLowerCase();
    if (lower.contains('png')) return MimeType.png;
    if (lower.contains('gif')) return MimeType.gif;
    if (lower.contains('bmp')) return MimeType.bmp;
    if (lower.contains('tiff') || lower.contains('tif')) return MimeType.tiff;
    if (lower.contains('jpeg') || lower.contains('jpg')) return MimeType.jpeg;
    return null;
  }
}

/// 写标签的便捷入口：失败只记日志、不抛出（归档流程继续）。
Future<bool> tryWriteAudioTags(
  AudioTagWriter writer,
  String path,
  AudioTagMetadata metadata,
) async {
  try {
    await writer.write(path, metadata);
    return true;
  } catch (e) {
    AppLogger.instance.warn(
      LogModule.storage,
      '写入音频标签失败，继续归档',
      fields: {'path': path, 'kind': describeError(e)},
      exception: e,
    );
    return false;
  }
}
