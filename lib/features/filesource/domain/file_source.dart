/// 文件源抽象：宿主内置的文件协议层（local / smb / webdav / nfs / sftp）。
///
/// 纯领域接口，不依赖平台或具体协议实现；实现放在 `data/` 下。
/// 语义见 `docs/local-library-model-refactor.md` §1.3。
library;

/// 文件源类型。
enum FileSourceKind {
  local('local', '本地目录'),
  smb('smb', 'SMB'),
  webdav('webdav', 'WebDAV'),
  nfs('nfs', 'NFS'),
  sftp('sftp', 'SFTP');

  const FileSourceKind(this.wire, this.label);

  /// 持久化值（`file_sources.kind`）。
  final String wire;

  /// 界面展示名。
  final String label;

  static FileSourceKind? fromWire(String? value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    return null;
  }
}

/// 文件条目（相对根目录的路径 + 元数据）。
class FileEntry {
  const FileEntry({
    required this.path,
    required this.size,
    required this.mtimeMs,
    required this.isDirectory,
  });

  /// 相对根目录的路径（统一 `/` 分隔，不含前导 `/`）。
  final String path;

  /// 字节大小；目录为 0。
  final int size;

  /// 修改时间（Unix 毫秒）。
  final int mtimeMs;

  /// 是否目录。
  final bool isDirectory;

  @override
  String toString() => 'FileEntry($path, $size, dir=$isDirectory)';
}

/// 字节区间（闭区间，与 HTTP Range 语义一致）。
class ByteRange {
  const ByteRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;

  /// 解析 `bytes=start-end` 形式的 Range 头。
  ///
  /// 支持 `bytes=start-`（到末尾）与 `bytes=-suffix`（末尾 N 字节），
  /// 解析失败返回 null。
  static ByteRange? parse(String? header, int totalLength) {
    if (header == null) return null;
    final text = header.trim();
    if (!text.toLowerCase().startsWith('bytes=')) return null;
    final spec = text.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final startText = spec.substring(0, dash).trim();
    final endText = spec.substring(dash + 1).trim();
    if (totalLength <= 0) return null;
    if (startText.isEmpty) {
      // bytes=-N：最后 N 字节。
      final suffix = int.tryParse(endText);
      if (suffix == null || suffix <= 0) return null;
      final start = totalLength - suffix < 0 ? 0 : totalLength - suffix;
      return ByteRange(start, totalLength - 1);
    }
    final start = int.tryParse(startText);
    if (start == null || start < 0 || start >= totalLength) return null;
    final end = endText.isEmpty
        ? totalLength - 1
        : (int.tryParse(endText) ?? totalLength - 1);
    if (end < start) return null;
    return ByteRange(start, end > totalLength - 1 ? totalLength - 1 : end);
  }

  @override
  bool operator ==(Object other) =>
      other is ByteRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => 'ByteRange($start-$end)';
}

/// 按字节范围读取的结果：流 + 元数据。
class FileRangeStream {
  const FileRangeStream({
    required this.stream,
    required this.totalLength,
    this.contentType,
  });

  /// 指定区间的字节流（调用方负责消费或取消）。
  final Stream<List<int>> stream;

  /// 整个文件的总长度（用于 Content-Range / 206）。
  final int totalLength;

  /// 已知的内容类型（可空，由调用方嗅探）。
  final String? contentType;
}

/// 文件源接口。
abstract interface class FileSource {
  /// 文件源 id（`file_sources.id`）。
  int get id;

  /// 文件源类型。
  FileSourceKind get kind;

  /// 根路径（本地目录的绝对路径 / 远端根目录或共享路径）。
  String get rootPath;

  /// 列目录（递归或单层）；返回相对路径 + 元数据。
  Stream<FileEntry> list({required String path, bool recursive = false});

  /// 文件元数据（不存在返回 null）。
  Future<FileEntry?> stat(String path);

  /// 按字节范围读取（播放代理用；range 为空表示整文件）。
  Future<FileRangeStream> openRead(String path, {ByteRange? range});

  /// 连接测试（设置页用）。
  Future<void> testConnection();

  /// 释放底层连接（网络协议实现需要；本地实现为空操作）。
  ///
  /// 实例由 `FileSourceRepository` 缓存复用，配置变更或删除时统一调用。
  Future<void> close();
}
