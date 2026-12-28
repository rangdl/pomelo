import 'dart:typed_data';

import 'package:package_info_plus/package_info_plus.dart';

import '../../library/data/database.dart';
import '../domain/backup_manifest.dart';
import 'backup_archive.dart';
import 'backup_repository.dart';

/// 本地文件备份的编排：导出 zip 字节 / 从 zip 字节恢复。
///
/// 与 WebDAV 备份共用同一套归档与还原逻辑（[BackupRepository] +
/// [BackupArchive]），区别只是不经过网络：导出产物由页面负责落盘或分享，
/// 恢复输入由页面读入文件字节。恢复的失败回滚在 [BackupRepository.import]
/// 内部完成，这里不重复实现。
class LocalBackupService {
  LocalBackupService({this.database});

  /// 本地媒体库库。收藏 / 历史 / 插件 / 播放快照都在这里。
  final LibraryDatabase? database;

  Future<BackupRepository> _repository() async {
    final info = await PackageInfo.fromPlatform();
    return BackupRepository(
      appVersion: '${info.version}+${info.buildNumber}',
      database: database,
    );
  }

  /// 按 [sections] 打包成 zip 字节（与 WebDAV 备份同一套归档逻辑）。
  ///
  /// [includeCredentials] 与 WebDAV 备份的开关一致：默认剔除插件登录凭证。
  Future<Uint8List> export({
    required Set<String> sections,
    bool includeCredentials = false,
  }) async {
    final repo = await _repository();
    final bundle = await repo.export(
      sections,
      includeCredentials: includeCredentials,
    );
    return BackupArchive.encode(bundle);
  }

  /// 解析备份文件字节（zip，兼容旧版单 JSON）。
  ///
  /// 格式不合法、版本不兼容或校验失败时抛 [BackupFormatException]。
  BackupBundle decode(List<int> bytes) => BackupArchive.decode(bytes);

  /// 把已解析的备份包写回本地。
  ///
  /// 走 [BackupRepository.import]：勾选范围全量覆盖、未勾选范围清空、
  /// 单项失败自动回滚。
  Future<({List<String> written, List<String> failed})> restoreBundle(
    BackupBundle bundle, {
    Set<String>? sections,
  }) async {
    final repo = await _repository();
    return repo.import(bundle, sections: sections);
  }
}
