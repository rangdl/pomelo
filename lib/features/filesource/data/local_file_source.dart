import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../domain/file_source.dart';

/// 本地目录文件源：`dart:io` 直接读写。
class LocalFileSource implements FileSource {
  LocalFileSource({required this.id, required String rootPath})
    : rootPath = p.normalize(rootPath);

  @override
  final int id;

  @override
  final String rootPath;

  @override
  FileSourceKind get kind => FileSourceKind.local;

  String _abs(String relative) {
    final clean = relative
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'^/+'), '');
    if (clean.isEmpty) return rootPath;
    return p.join(rootPath, p.joinAll(clean.split('/')));
  }

  String _rel(String absolute) {
    final rel = p.relative(absolute, from: rootPath);
    return rel.replaceAll('\\', '/');
  }

  @override
  Stream<FileEntry> list({
    required String path,
    bool recursive = false,
  }) async* {
    final dir = Directory(_abs(path));
    if (!await dir.exists()) {
      throw FileSystemException('目录不存在', dir.path);
    }
    final rootAbs = p.normalize(dir.absolute.path);
    await for (final entity in dir.list(
      recursive: recursive,
      followLinks: false,
    )) {
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      final isDir = type == FileSystemEntityType.directory;
      if (!isDir && type != FileSystemEntityType.file) continue;
      final stat = await entity.stat();
      final abs = p.normalize(entity.absolute.path);
      final rel = _rel(abs);
      // 跳过根目录自身与根目录之外的内容。
      if (rel.isEmpty || rel.startsWith('..')) continue;
      yield FileEntry(
        path: rel,
        size: isDir ? 0 : stat.size,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
        isDirectory: isDir,
      );
    }
    // 保证根目录存在性检查对空目录也生效。
    if (rootAbs.isEmpty) return;
  }

  @override
  Future<FileEntry?> stat(String path) async {
    final file = File(_abs(path));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    final stat = await file.stat();
    final isDir = type == FileSystemEntityType.directory;
    return FileEntry(
      path: path,
      size: isDir ? 0 : stat.size,
      mtimeMs: stat.modified.millisecondsSinceEpoch,
      isDirectory: isDir,
    );
  }

  @override
  Future<FileRangeStream> openRead(String path, {ByteRange? range}) async {
    final file = File(_abs(path));
    if (!await file.exists()) {
      throw FileSystemException('文件不存在', file.path);
    }
    final total = await file.length();
    final contentType = _contentTypeOf(path);
    // 空文件：没有可读字节，直接返回空流（不能对 clamp(0, -1) 求值）。
    if (total == 0) {
      return FileRangeStream(
        stream: const Stream<List<int>>.empty(),
        totalLength: 0,
        contentType: contentType,
      );
    }
    // 起点越界（>= total）时返回空流，避免钳到末尾后读到错误区间。
    if (range != null && range.start >= total) {
      return FileRangeStream(
        stream: const Stream<List<int>>.empty(),
        totalLength: total,
        contentType: contentType,
      );
    }
    final start = range?.start ?? 0;
    final end = range?.end ?? (total - 1);
    final safeStart = start.clamp(0, total - 1);
    final safeEnd = end.clamp(safeStart, total - 1);
    final stream = file.openRead(safeStart, safeEnd + 1);
    return FileRangeStream(
      stream: stream,
      totalLength: total,
      contentType: contentType,
    );
  }

  @override
  Future<void> testConnection() async {
    final dir = Directory(rootPath);
    if (!await dir.exists()) {
      throw FileSystemException('目录不存在', rootPath);
    }
  }

  @override
  Future<void> close() async {}

  static String? _contentTypeOf(String path) {
    final ext = p.extension(path).toLowerCase();
    return audioMimeTypeOfExtension(ext);
  }
}

/// 扩展名 → MIME（仅音频；未知返回 null）。
String? audioMimeTypeOfExtension(String ext) => switch (ext.toLowerCase()) {
  '.mp3' => 'audio/mpeg',
  '.flac' => 'audio/flac',
  '.m4a' || '.aac' || '.mp4' => 'audio/mp4',
  '.ogg' || '.oga' => 'audio/ogg',
  '.opus' => 'audio/opus',
  '.wav' => 'audio/wav',
  '.ape' => 'audio/ape',
  '.wma' => 'audio/x-ms-wma',
  '.aiff' || '.aif' => 'audio/aiff',
  '.dsf' || '.dff' => 'audio/dsd',
  _ => null,
};

/// 是否音频文件扩展名（扫描器用）。
bool isAudioExtension(String ext) => audioMimeTypeOfExtension(ext) != null;

/// 是否 CUE 文件。
bool isCueExtension(String ext) => ext.toLowerCase() == '.cue';
