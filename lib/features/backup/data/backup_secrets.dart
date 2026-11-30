import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// WebDAV 密码的存取：只写 [FlutterSecureStorage]，绝不落 settings.json / 备份包。
///
/// iOS 走 Keychain、Android 走 Keystore 加密、桌面端走系统加密存储。
class BackupSecrets {
  BackupSecrets([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const _passwordKey = 'webdav_password';

  Future<String?> readPassword() async {
    try {
      return await _storage.read(key: _passwordKey);
    } catch (_) {
      // 读取失败（平台不支持/被锁）时视为未设置，UI 会提示重新输入。
      return null;
    }
  }

  Future<void> writePassword(String password) async {
    await _storage.write(key: _passwordKey, value: password);
  }

  Future<void> clearPassword() async {
    await _storage.delete(key: _passwordKey);
  }
}
