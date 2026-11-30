import 'package:package_info_plus/package_info_plus.dart';

import '../domain/backup_manifest.dart';
import 'backup_config.dart';
import 'backup_repository.dart';
import 'webdav_client.dart';

/// 备份/恢复的编排：把配置、凭据、WebDAV 客户端与本地仓库串起来。
///
/// 不依赖 Riverpod，纯逻辑，便于单测（本地起 mock HTTP server 即可）。
class BackupService {
  BackupService({
    required this.config,
    required this.password,
    required this.allowInvalidCertificate,
  });

  final BackupConfig config;
  final String password;
  final bool allowInvalidCertificate;

  WebDavClient _client() => WebDavClient(
    baseUrl: config.baseUrl,
    username: config.username,
    password: password,
    allowInvalidCertificate: allowInvalidCertificate,
  );

  Future<BackupRepository> _repository() async {
    final info = await PackageInfo.fromPlatform();
    return BackupRepository(appVersion: '${info.version}+${info.buildNumber}');
  }

  /// 执行备份：确保远端目录存在 → 按范围打包 → 原子替换最新一份。
  ///
  /// 先 PUT 到临时名、再 MOVE 覆盖正式名：直接 PUT 覆盖时中途断网会把唯一
  /// 备份截断。若服务器不支持 MOVE（405/501），回退为直接 PUT。
  Future<BackupBundle> backup() async {
    final repo = await _repository();
    final bundle = await repo.export(config.effectiveSections);
    final client = _client();
    await client.ensureDirectory(BackupRepository.remoteDir);
    final bytes = bundle.encode();
    final tmpPath = '$_remotePath.tmp';
    try {
      await client.upload(tmpPath, bytes);
      await client.move(tmpPath, _remotePath);
    } on WebDavException catch (e) {
      // 服务器不实现 MOVE：退化为直接 PUT（无原子性，但总比不能备份强）。
      if (e.statusCode == 405 || e.statusCode == 501) {
        await client.upload(_remotePath, bytes);
      } else {
        rethrow;
      }
    }
    return bundle;
  }

  /// 执行恢复：GET 最新一份 → 解析校验 → 逐个写回。返回每个 section 结果。
  Future<({List<String> written, List<String> failed})> restore() async {
    final client = _client();
    final bytes = await client.download(_remotePath);
    final bundle = BackupBundle.decode(bytes);
    final repo = await _repository();
    return repo.import(bundle);
  }

  /// 连接测试：PROPFIND 根目录，校验地址与凭据。
  Future<void> testConnection() => _client().ping();

  /// 远端是否已有备份。
  Future<bool> hasRemoteBackup() =>
      _client().exists(_remotePath);

  String get _remotePath =>
      '${BackupRepository.remoteDir}/${BackupRepository.remoteFileName}';
}
