import 'dart:convert';

/// WebDAV 备份包的格式与序列化。
///
/// 备份内容按「范围」可选，未选中的项不会写入包内，恢复时也不会触碰本地对应数据。
/// 包内只含用户数据（设置/收藏/历史/插件/播放快照/字体），不含任何缓存或凭据。
class BackupManifest {
  const BackupManifest({
    required this.format,
    required this.createdAt,
    required this.appVersion,
    required this.os,
    required this.contains,
  });

  /// 备份包格式版本。结构发生不兼容变化时递增。
  final int format;

  /// 生成时间（UTC，ISO-8601）。
  final DateTime createdAt;

  /// 生成时的 App 版本（便于排查）。
  final String appVersion;

  /// 生成时的操作系统标识。
  final String os;

  /// 包内实际包含的数据项 key（见 [BackupSection]）。
  final List<String> contains;

  Map<String, dynamic> toJson() => {
    'format': format,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'appVersion': appVersion,
    'os': os,
    'contains': contains,
  };

  static BackupManifest fromJson(Map<String, dynamic> json) {
    return BackupManifest(
      format: (json['format'] as num?)?.toInt() ?? 0,
      createdAt:
          DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      appVersion: json['appVersion'] as String? ?? '',
      os: json['os'] as String? ?? '',
      contains: (json['contains'] as List?)?.whereType<String>().toList() ?? [],
    );
  }
}

/// 备份范围：每个 key 对应一类可独立勾选的用户数据。
enum BackupSection {
  settings('settings', '设置'),
  favorites('favorites', '收藏'),
  history('history', '播放历史'),
  plugins('plugins', '插件'),
  playback('playback', '播放快照'),
  font('font', '自定义字体');

  const BackupSection(this.key, this.label);

  final String key;
  final String label;

  /// 是否默认勾选（字体较大，默认不备）。
  bool get defaultSelected => this != BackupSection.font;

  static BackupSection? fromKey(String key) {
    for (final s in values) {
      if (s.key == key) return s;
    }
    return null;
  }
}

/// 一个完整的备份包（manifest + 各数据项）。
///
/// 数据项按 [BackupSection.key] 存放，只有被选中的范围才会出现在 [sections] 里。
class BackupBundle {
  const BackupBundle({required this.manifest, required this.sections});

  /// 当前支持的格式版本。恢复时会拒绝比它更高的版本。
  static const int currentFormat = 1;

  final BackupManifest manifest;
  final Map<String, dynamic> sections;

  List<String> get contains => manifest.contains;

  Map<String, dynamic> toJson() => {
    'manifest': manifest.toJson(),
    ...sections,
  };

  /// 编码为紧凑 JSON 字节（UTF-8）。
  List<int> encode() => utf8.encode(jsonEncode(toJson()));

  /// 从字节解析备份包；格式非法或版本过高时抛 [BackupFormatException]。
  static BackupBundle decode(List<int> bytes) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw BackupFormatException('备份文件不是有效的 JSON：$e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw BackupFormatException('备份文件结构不正确');
    }
    final manifestRaw = decoded['manifest'];
    if (manifestRaw is! Map<String, dynamic>) {
      throw BackupFormatException('备份文件缺少 manifest');
    }
    final manifest = BackupManifest.fromJson(manifestRaw);
    if (manifest.format > currentFormat) {
      throw BackupFormatException(
        '备份来自更新版本的 App（格式 ${manifest.format}），请升级后再恢复',
      );
    }
    if (manifest.format <= 0) {
      throw BackupFormatException('备份文件格式版本无效');
    }
    final sections = <String, dynamic>{};
    for (final key in manifest.contains) {
      if (decoded.containsKey(key)) sections[key] = decoded[key];
    }
    return BackupBundle(manifest: manifest, sections: sections);
  }
}

/// 备份格式错误（供 UI 展示可读提示）。
class BackupFormatException implements Exception {
  BackupFormatException(this.message);

  final String message;

  @override
  String toString() => message;
}
