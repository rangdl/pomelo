import '../../library/data/database.dart';
import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'file_source_repository.dart';
import 'nfs_file_source.dart';
import 'sftp_file_source.dart';
import 'smb_file_source.dart';
import 'webdav_file_source.dart';

/// 注册四个网络文件源的工厂（WebDAV / SFTP / SMB / NFS）。
///
/// `FileSourceRepository.buildSource` 按 `kind` 查 `sourceFactories` 构建实例；
/// 网络协议实现放在本模块，启动时（`main.dart`）调用一次即可。重复调用幂等。
void registerNetworkFileSources() {
  FileSourceRepository.registerFactory(
    FileSourceKind.webdav,
    (row) => WebDavFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: FileSourceConfig.parse(row.configJson, rootPath: row.rootPath),
    ),
  );
  FileSourceRepository.registerFactory(
    FileSourceKind.sftp,
    (row) => SftpFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: FileSourceConfig.parse(row.configJson, rootPath: row.rootPath),
    ),
  );
  FileSourceRepository.registerFactory(
    FileSourceKind.smb,
    (row) => SmbFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: FileSourceConfig.parse(row.configJson, rootPath: row.rootPath),
    ),
  );
  FileSourceRepository.registerFactory(
    FileSourceKind.nfs,
    (row) => NfsFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: FileSourceConfig.parse(row.configJson, rootPath: row.rootPath),
    ),
  );
}

/// 便于测试与调用方按行构建（不依赖 `FileSourceRepository` 实例）。
FileSource buildNetworkFileSource(FileSourceRow row) {
  final config = FileSourceConfig.parse(row.configJson, rootPath: row.rootPath);
  return switch (FileSourceKind.fromWire(row.kind)) {
    FileSourceKind.webdav => WebDavFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: config,
    ),
    FileSourceKind.sftp => SftpFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: config,
    ),
    FileSourceKind.smb => SmbFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: config,
    ),
    FileSourceKind.nfs => NfsFileSource(
      id: row.id,
      rootPath: row.rootPath,
      config: config,
    ),
    _ => throw UnsupportedError('不是网络文件源类型：${row.kind}'),
  };
}
