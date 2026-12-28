import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 文件源凭据（密码 / Token）的存取：只写 [FlutterSecureStorage]，绝不落
/// `file_sources.config_json`，也不随备份包导出。
///
/// 数据库里的 `credential_ref` 只是钥匙串键名；恢复备份后该列为空，
/// 需要用户重新填写密码。
class FileSourceSecrets {
  FileSourceSecrets([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  /// 为某条文件源生成默认钥匙串键名。
  static String refForUid(String uid) => 'file_source_password:$uid';

  Future<String?> readPassword(String credentialRef) async {
    try {
      return await _storage.read(key: credentialRef);
    } catch (_) {
      // 平台不支持或被锁时视为未设置。
      return null;
    }
  }

  Future<void> writePassword(String credentialRef, String password) async {
    await _storage.write(key: credentialRef, value: password);
  }

  Future<void> deletePassword(String credentialRef) async {
    try {
      await _storage.delete(key: credentialRef);
    } catch (_) {
      // 删除失败不影响主流程。
    }
  }
}
