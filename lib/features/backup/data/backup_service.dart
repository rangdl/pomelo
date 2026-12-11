import 'dart:async';

import 'package:package_info_plus/package_info_plus.dart';

import '../../../shared/logging/app_logger.dart';
import '../../library/data/database.dart';
import '../domain/backup_manifest.dart';
import 'backup_archive.dart';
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

  /// 执行备份：确保远端目录存在 → 按范围打包成 zip → 原子替换最新一份。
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
    final bytes = BackupArchive.encode(bundle);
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
    // 备份成功后清掉上一版遗留的单 JSON 备份：内容已被 zip 覆盖，
    // 留着只会让用户以为远端有两份、还可能误恢复旧的一份。
    unawaited(_deleteLegacyQuietly(client));
    return bundle;
  }

  /// 尽力删掉旧版单 JSON 备份（含它的 `.tmp`）。
  ///
  /// 删除失败不影响本次备份结果——旧文件留着也不会被优先读取，
  /// 只是占地方。
  Future<void> _deleteLegacyQuietly(WebDavClient client) async {
    for (final name in const [
      BackupRepository.legacyRemoteFileName,
      '${BackupRepository.legacyRemoteFileName}.tmp',
    ]) {
      final path = '${BackupRepository.remoteDir}/$name';
      try {
        if (await client.exists(path)) await client.delete(path);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '清理旧版备份文件失败（不影响本次备份）',
          fields: {'path': path, 'kind': describeError(e)},
        );
      }
    }
  }

  /// 执行恢复：GET 最新一份 → 解析校验 → 逐个写回。返回每个 section 结果。
  ///
  /// 优先级：新 zip 正式名 → 新 zip 的 `.tmp` → 旧版单 JSON →
  /// 旧版单 JSON 的 `.tmp`。后两者只为「升级后第一次恢复」服务：
  /// 用户升级前上传的备份是单 JSON，直接报「远端没有备份」等于让人白丢数据。
  /// [sections] 为本次要恢复的范围；为 null 时恢复包里实际包含的全部内容。
  /// 实际生效范围 = [sections] ∩ 包内内容。
  Future<({List<String> written, List<String> failed})> restore({
    Set<String>? sections,
  }) async {
    final client = _client();
    final bytes = await _downloadLatest(client);
    final bundle = BackupArchive.decode(bytes);
    final repo = await _repository();
    return repo.import(bundle, sections: sections);
  }

  /// 只下载并解析备份包，不做任何写入。
  ///
  /// 恢复流程分两步：先拿到包看里面有什么（给用户选恢复范围），确认后再
  /// 调 [restoreBundle]。避免「选范围」时为了看一眼内容就写盘。
  Future<BackupBundle> fetchLatest() async {
    final bytes = await _downloadLatest(_client());
    return BackupArchive.decode(bytes);
  }

  /// 恢复一个**已经下载好**的包（配合 [fetchLatest] 用，省掉第二次下载）。
  Future<({List<String> written, List<String> failed})> restoreBundle(
    BackupBundle bundle, {
    Set<String>? sections,
  }) async {
    final repo = await _repository();
    return repo.import(bundle, sections: sections);
  }

  /// 读取远端最新一份备份的字节，按新旧格式依次兜底。
  Future<List<int>> _downloadLatest(WebDavClient client) async {
    // 1. 新格式正式名。
    final current = await _tryDownload(client, _remotePath);
    if (current != null) return current;

    // 2. 新格式临时名：覆盖式 MOVE 中断时正式名会短暂缺失，而 `.tmp`
    //    是完整的（上一轮 PUT 已经成功）。
    final currentTmp = await _readUsable(client, _tmpPath);
    if (currentTmp != null) {
      _logTmpFallback(_tmpPath, currentTmp);
      return currentTmp;
    }

    // 3. 旧版单 JSON 正式名 / 临时名（升级前上传的备份）。
    for (final path in [_legacyRemotePath, '$_legacyRemotePath.tmp']) {
      final legacy = await _readUsable(client, path);
      if (legacy != null) {
        AppLogger.instance.info(
          LogModule.storage,
          '远端只有旧版单 JSON 备份，按兼容格式恢复',
          fields: {'path': path, 'bytes': '${legacy.length}'},
        );
        return legacy;
      }
    }

    // 什么都没有：把「新格式正式名不存在」的 404 抛给用户。
    throw WebDavException('远端没有找到备份文件', statusCode: 404);
  }

  /// 下载指定路径；404 返回 null，其它错误照常抛。
  Future<List<int>?> _tryDownload(WebDavClient client, String path) async {
    try {
      return await client.download(path);
    } on WebDavException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// 尽力读一份可用的备份：不存在或已损坏（解不开）都返回 null。
  ///
  /// 损坏判断直接复用 [BackupArchive.decode]——zip 与旧 JSON 都能识别，
  /// 避免把 `.tmp` 里的半截文件当成备份恢复进本地。
  Future<List<int>?> _readUsable(WebDavClient client, String path) async {
    final bytes = await _tryDownload(client, path);
    if (bytes == null) return null;
    try {
      BackupArchive.decode(bytes);
    } on BackupFormatException {
      return null;
    }
    return bytes;
  }

  void _logTmpFallback(String path, List<int> bytes) {
    AppLogger.instance.warn(
      LogModule.storage,
      '正式备份不存在，已回退读取临时文件',
      fields: {'path': path, 'bytes': '${bytes.length}'},
    );
  }

  /// 连接测试：PROPFIND 根目录，校验地址与凭据。
  Future<void> testConnection() => _client().ping();

  /// 远端是否已有备份。
  ///
  /// 旧版单 JSON 也算：升级后第一次打开设置页时远端可能还是旧格式，
  /// 报 false 会让「从远端恢复」入口被误判为无备份而禁用。
  Future<bool> hasRemoteBackup() async {
    final client = _client();
    for (final path in [
      _remotePath,
      _tmpPath,
      _legacyRemotePath,
      '$_legacyRemotePath.tmp',
    ]) {
      if (await client.exists(path)) return true;
    }
    return false;
  }

  String get _remotePath =>
      '${BackupRepository.remoteDir}/${BackupRepository.remoteFileName}';

  String get _legacyRemotePath =>
      '${BackupRepository.remoteDir}/${BackupRepository.legacyRemoteFileName}';

  String get _tmpPath => '$_remotePath.tmp';
}
