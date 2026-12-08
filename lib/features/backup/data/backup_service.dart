import 'package:package_info_plus/package_info_plus.dart';

import '../../../shared/logging/app_logger.dart';
import '../../library/data/database.dart';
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
    this.database,
  });

  final BackupConfig config;
  final String password;
  final bool allowInvalidCertificate;

  /// 本地媒体库库。收藏 / 历史 / 插件 / 播放快照都在这里。
  final LibraryDatabase? database;

  WebDavClient _client() => WebDavClient(
    baseUrl: config.baseUrl,
    username: config.username,
    password: password,
    allowInvalidCertificate: allowInvalidCertificate,
  );

  Future<BackupRepository> _repository() async {
    final info = await PackageInfo.fromPlatform();
    return BackupRepository(
      appVersion: '${info.version}+${info.buildNumber}',
      database: database,
    );
  }

  /// 执行备份：确保远端目录存在 → 按范围打包 → 原子替换最新一份。
  ///
  /// 先 PUT 到临时名、再 MOVE 覆盖正式名：直接 PUT 覆盖时中途断网会把唯一
  /// 备份截断。若服务器不支持 MOVE（405/501），回退为直接 PUT。
  Future<BackupBundle> backup() async {
    final repo = await _repository();
    final bundle = await repo.export(
      config.effectiveSections,
      includeCredentials: config.includeCredentials,
    );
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
  ///
  /// 正式备份文件不存在时回退读 `.tmp`：覆盖式 MOVE 在坚果云上要靠
  /// 「先删目标再 MOVE」，两次请求之间若断网/被杀，正式名会短暂缺失，
  /// 而 `.tmp` 是完整的（上一轮 PUT 已经成功）。只认正式名会让用户
  /// 在这种情况下误以为「远端没有备份」，白丢一次可恢复的机会。
  Future<({List<String> written, List<String> failed})> restore() async {
    final client = _client();
    final bytes = await _downloadLatest(client);
    final bundle = BackupBundle.decode(bytes);
    final repo = await _repository();
    return repo.import(bundle);
  }

  /// 读取远端最新一份备份的字节，正式名缺失时回退到 `.tmp`。
  Future<List<int>> _downloadLatest(WebDavClient client) async {
    try {
      return await client.download(_remotePath);
    } on WebDavException catch (e) {
      if (e.statusCode != 404) rethrow;
      // 正式名不存在：可能是上一次覆盖式 MOVE 中断留下的中间态。
      final fallback = await _downloadTmpIfUsable(client);
      if (fallback == null) rethrow; // 确实没有备份，把原始 404 抛给用户
      AppLogger.instance.warn(
        LogModule.storage,
        '正式备份不存在，已回退读取临时文件',
        fields: {'path': _tmpPath, 'bytes': '${fallback.length}'},
      );
      return fallback;
    }
  }

  /// 尽力读 `.tmp`；不存在或已损坏（解码失败）都返回 null。
  ///
  /// 这里只做「字节能解出合法备份包」的校验，真正的导入交给 [BackupBundle.decode]
  /// 再走一遍——重复校验但值得，避免把半个文件当成备份恢复进本地。
  Future<List<int>?> _downloadTmpIfUsable(WebDavClient client) async {
    final List<int> bytes;
    try {
      bytes = await client.download(_tmpPath);
    } on WebDavException {
      return null; // `.tmp` 也不在：远端确实没有备份
    }
    try {
      BackupBundle.decode(bytes);
    } on BackupFormatException {
      return null; // `.tmp` 是中断留下的半截文件，不能用
    }
    return bytes;
  }

  /// 连接测试：PROPFIND 根目录，校验地址与凭据。
  Future<void> testConnection() => _client().ping();

  /// 远端是否已有备份。
  ///
  /// `.tmp` 也算：覆盖式 MOVE 中断时正式名会短暂缺失，但 `.tmp` 是完整可恢复的，
  /// 这里报 false 会让「从远端恢复」入口被误判为无备份而禁用。
  Future<bool> hasRemoteBackup() async {
    final client = _client();
    if (await client.exists(_remotePath)) return true;
    return client.exists(_tmpPath);
  }

  String get _remotePath =>
      '${BackupRepository.remoteDir}/${BackupRepository.remoteFileName}';

  String get _tmpPath => '$_remotePath.tmp';
}
