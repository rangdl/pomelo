/// 音频文件标签写入的抽象接口。
///
/// 「边听边存」把缓存归档进本地音乐库前，把曲目元数据与封面写进文件。
/// 具体实现（audiotags）依赖原生库，单测里注入假实现即可验证归档流程，
/// 不必加载 Rust 动态库。
library;

import 'dart:typed_data';

/// 一条待写入的标签。
class AudioTagMetadata {
  const AudioTagMetadata({
    required this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.year,
    this.genre,
    this.trackNumber,
    this.lyrics,
    this.coverBytes,
    this.coverMimeType,
  });

  final String title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? year;
  final String? genre;
  final int? trackNumber;
  final String? lyrics;

  /// 封面图片原始字节；null 表示没有封面可写。
  final Uint8List? coverBytes;

  /// 封面图片的 MIME（`image/jpeg` / `image/png` 等）。
  final String? coverMimeType;
}

/// 标签写入器接口。
abstract class AudioTagWriter {
  /// 把 [metadata] 写入 [path] 指向的音频文件。
  ///
  /// 失败时抛异常，由调用方决定是否降级（归档仍可继续）。
  Future<void> write(String path, AudioTagMetadata metadata);
}
