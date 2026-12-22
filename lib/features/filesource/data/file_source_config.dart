import 'dart:convert';

/// 网络文件源配置（`file_sources.config_json`）的统一解析。
///
/// 字段约定（设置页表单与各文件源实现共用）：
/// - `host`：主机名或 IP（SMB 也可写 `host/share`，或用 `share` 单独指定）；
/// - `port`：端口（缺省按协议默认：WebDAV 80/443、SFTP 22、SMB 445、NFS 2049）；
/// - `path`：远端根路径（各协议自己解释）；
/// - `username` / `password`：认证凭据（当前暂存 config_json，后续接钥匙串）；
/// - `domain`：SMB 域；
/// - `share`：SMB 共享名（缺省从 `root_path` 或 `host` 解析）；
/// - `secure`：WebDAV 是否 https；
/// - `allowInvalidCertificate`：是否放宽证书校验（自签证书场景）。
class FileSourceConfig {
  const FileSourceConfig({
    required this.host,
    required this.port,
    required this.path,
    required this.username,
    required this.password,
    required this.domain,
    required this.share,
    required this.secure,
    required this.allowInvalidCertificate,
  });

  final String host;
  final int? port;
  final String path;
  final String username;
  final String password;
  final String domain;
  final String share;
  final bool secure;
  final bool allowInvalidCertificate;

  /// `config_json` 中属于凭据的键：这些键不应落库/进备份，统一放钥匙串。
  static const Set<String> sensitiveKeys = {
    'password',
    'token',
    'secret',
    'apiKey',
    'api_key',
  };

  /// 剔除配置 JSON 里的敏感键（密码等），返回规范化后的 JSON 字符串。
  ///
  /// 损坏或非对象的配置原样返回（由各实现按空处理）。
  static String stripSensitive(String configJson) {
    final text = configJson.trim();
    if (text.isEmpty) return configJson;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return configJson;
      final cleaned = <String, dynamic>{
        for (final entry in decoded.entries)
          if (!sensitiveKeys.contains('${entry.key}'))
            '${entry.key}': entry.value,
      };
      return jsonEncode(cleaned);
    } catch (_) {
      return configJson;
    }
  }

  /// 把 [password] 合并进配置 JSON（仅内存中使用，不落库）。
  static String withPassword(String configJson, String password) {
    Map<String, dynamic> map = const <String, dynamic>{};
    final text = configJson.trim();
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          map = <String, dynamic>{
            for (final entry in decoded.entries) '${entry.key}': entry.value,
          };
        }
      } catch (_) {
        // 损坏的配置按空处理。
      }
    }
    return jsonEncode({...map, 'password': password});
  }

  static FileSourceConfig parse(String configJson, {String rootPath = ''}) {
    Map<String, dynamic> map = const <String, dynamic>{};
    final text = configJson.trim();
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          map = <String, dynamic>{
            for (final entry in decoded.entries) '${entry.key}': entry.value,
          };
        }
      } catch (_) {
        // 损坏的配置按空处理，由各实现按必填项报错。
      }
    }
    String textOf(Object? v) => v == null ? '' : '$v'.trim();
    int? intOf(Object? v) {
      if (v is int) return v;
      if (v is num) return v.round();
      return int.tryParse(textOf(v));
    }

    final rawPath = textOf(map['path']).isNotEmpty
        ? textOf(map['path'])
        : rootPath.trim();
    return FileSourceConfig(
      host: textOf(map['host']),
      port: intOf(map['port']),
      path: rawPath,
      username: textOf(map['username']),
      password: map['password'] == null ? '' : '${map['password']}',
      domain: textOf(map['domain']),
      share: textOf(map['share']),
      secure: map['secure'] is bool ? map['secure'] as bool : false,
      allowInvalidCertificate: map['allowInvalidCertificate'] == true,
    );
  }

  /// 规范化相对路径（统一 `/` 分隔、去掉前导 `/`）。
  static String normalizeRelative(String path) {
    var clean = path.replaceAll('\\', '/');
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    while (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }
    return clean;
  }

  /// 把根路径与相对路径拼成远端绝对路径（`/` 开头）。
  static String joinRemote(String root, String relative) {
    final r = normalizeRelative(root);
    final rel = normalizeRelative(relative);
    if (r.isEmpty) return rel.isEmpty ? '/' : '/$rel';
    if (rel.isEmpty) return '/$r';
    return '/$r/$rel';
  }
}
