import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../domain/backup_manifest.dart';

/// 备份包的打包/解包：把 [BackupBundle] 编成 zip，或从 zip 还原。
///
/// **包里每个功能一个文件**，manifest 记录文件清单与校验和：
///
/// ```
/// manifest.json                    清单（格式版本、时间、文件表）
/// settings.json                    设置
/// favorites.json                   收藏
/// history.json                     播放历史
/// playback.json                    播放快照
/// plugins.json                     插件记录
/// plugin-storage/<id>.json         插件自己的持久化键值
/// fonts/<字体文件名>                自定义字体（原始二进制，不再 base64）
/// ```
///
/// 兼容：旧版本上传的是单个 JSON 包（`format: 1`），[decode] 认得它并
/// 转成新结构，所以升级后旧备份仍然能恢复。
class BackupArchive {
  const BackupArchive._();

  /// 清单文件在 zip 内的路径。
  static const String manifestPath = 'manifest.json';

  /// zip 魔数：`PK\x03\x04`（本地文件头）。
  static const List<int> _zipMagic = [0x50, 0x4B, 0x03, 0x04];

  /// 字节看起来是不是 zip。
  ///
  /// 恢复时用它区分新包与旧 JSON 包，**不靠后缀名**：用户可能把文件改过名，
  /// 或者服务端对 `.zip` 做了奇怪的重命名。
  static bool looksLikeZip(List<int> bytes) {
    if (bytes.length < _zipMagic.length) return false;
    for (var i = 0; i < _zipMagic.length; i++) {
      if (bytes[i] != _zipMagic[i]) return false;
    }
    return true;
  }

  /// 把备份包编成 zip 字节。
  ///
  /// 清单固定写成第一项，便于人工排查时先看到它。JSON 走得快（体积小），
  /// 字体是二进制也照常 deflate——zip 里的压缩级别统一用默认值。
  static Uint8List encode(BackupBundle bundle) {
    final archive = Archive();
    // 用 ArchiveFile.bytes 而不是 (name, size, data)：后者要手填 size，
    // 填错（比如 0）会让解包方按 0 字节解压而抛 FormatException。
    archive.add(ArchiveFile.bytes(manifestPath, bundle.manifest.encode()));
    for (final entry in bundle.entries) {
      archive.add(ArchiveFile.bytes(entry.path, entry.bytes));
    }
    return ZipEncoder().encodeBytes(archive);
  }

  /// 从字节还原备份包。
  ///
  /// 自动识别 zip 与旧版单 JSON 包；两者都认不出、或清单版本过高时抛
  /// [BackupFormatException]。
  ///
  /// 解包时会做路径安全检查：zip 里的条目路径若带 `..` 或绝对路径，
  /// 直接拒绝。恢复只把内容写进内存并由调用方落到固定目录，但插件存储
  /// 与字体都要按条目名落盘，留一个穿越漏洞不值得。
  static BackupBundle decode(List<int> bytes) {
    if (looksLikeZip(bytes)) return _decodeZip(bytes);
    return decodeLegacyJson(bytes);
  }

  static BackupBundle _decodeZip(List<int> bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes, verify: false);
    } catch (e) {
      throw BackupFormatException('备份压缩包无法解开：$e');
    }

    final manifestFile = archive.files
        .where((f) => f.name == manifestPath)
        .firstOrNull;
    if (manifestFile == null) {
      throw BackupFormatException('备份包缺少 manifest.json');
    }
    final manifest = BackupManifest.decode(manifestFile.content);

    // 以清单为准：清单没记的文件一律忽略，避免包里混入无关内容；
    // 清单记了但包里没有的文件视为包损坏。
    final byPath = <String, ArchiveFile>{};
    for (final f in archive.files) {
      if (f.name == manifestPath) continue;
      byPath[f.name] = f;
    }

    final entries = <BackupEntry>[];
    for (final meta in manifest.entries) {
      final path = _safeEntryPath(meta.path);
      final file = byPath[path];
      if (file == null) {
        throw BackupFormatException('备份包缺少清单里的文件：$path');
      }
      final data = file.content;
      if (meta.size > 0 && data.length != meta.size) {
        throw BackupFormatException(
          '备份包内 $path 大小不符（清单 ${meta.size}，实际 ${data.length}）',
        );
      }
      final entry = BackupEntry(path: path, section: meta.section, bytes: data);
      // 校验和在备份时已算好；恢复前重算一次，损坏的文件不会被写进本地。
      if (meta.sha256.isNotEmpty && meta.sha256 != entry.sha256Hex) {
        throw BackupFormatException('备份包内 $path 校验失败，文件可能已损坏');
      }
      entries.add(entry);
    }
    return BackupBundle(manifest: manifest, entries: entries);
  }

  /// 校验 zip 内条目路径：不允许绝对路径与 `..`。
  static String _safeEntryPath(String path) {
    final p = path.replaceAll('\\', '/');
    if (p.isEmpty || p.startsWith('/') || p.contains(':')) {
      throw BackupFormatException('备份包包含非法路径：$path');
    }
    for (final seg in p.split('/')) {
      if (seg == '..' || seg == '.') {
        throw BackupFormatException('备份包包含非法路径：$path');
      }
    }
    return p;
  }

  /// 解析旧版单 JSON 包（`format: 1`），转成新结构。
  ///
  /// 旧包的形状是 `{manifest: {...}, settings: {...}, favorites: [...], ...}`，
  /// 字体是 `{name, base64}` 内联。转换后字体落到 `fonts/<name>` 二进制，
  /// 其余 section 各落一个 `<key>.json`。
  static BackupBundle decodeLegacyJson(List<int> bytes) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw BackupFormatException('备份文件不是有效的 JSON 或 zip：$e');
    }
    if (decoded is! Map) throw BackupFormatException('备份文件结构不正确');
    final map = Map<String, dynamic>.from(decoded.cast<dynamic, dynamic>());

    final manifestRaw = map['manifest'];
    if (manifestRaw is! Map) throw BackupFormatException('备份文件缺少 manifest');
    final legacyManifest = Map<String, dynamic>.from(
      manifestRaw.cast<dynamic, dynamic>(),
    );
    final legacyFormat = (legacyManifest['format'] as num?)?.toInt() ?? 0;
    if (legacyFormat > 1) {
      throw BackupFormatException('备份来自更新版本的 App（格式 $legacyFormat），请升级后再恢复');
    }
    if (legacyFormat <= 0) throw BackupFormatException('备份文件格式版本无效');

    final contains =
        (legacyManifest['contains'] as List?)?.whereType<String>().toList() ??
        const <String>[];

    final entries = <BackupEntry>[];
    for (final key in contains) {
      if (!map.containsKey(key)) continue;
      final section = BackupSection.fromKey(key);
      if (section == null) continue;
      if (section == BackupSection.font) {
        final font = map[key];
        if (font is Map) {
          final name = '${font['name'] ?? ''}';
          final b64 = '${font['base64'] ?? ''}';
          if (name.isEmpty || b64.isEmpty) continue;
          try {
            entries.add(
              BackupEntry(
                path: 'fonts/${_safeFileName(name)}',
                section: key,
                bytes: base64Decode(b64),
              ),
            );
          } catch (e) {
            throw BackupFormatException('旧备份里的字体数据无效：$e');
          }
        }
        continue;
      }
      entries.add(
        BackupEntry(
          path: '$key.json',
          section: key,
          bytes: utf8.encode(jsonEncode(map[key])),
        ),
      );
    }

    final manifest = BackupManifest(
      format: BackupManifest.currentFormat,
      createdAt:
          DateTime.tryParse('${legacyManifest['createdAt'] ?? ''}') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      appVersion: '${legacyManifest['appVersion'] ?? ''}',
      os: '${legacyManifest['os'] ?? ''}',
      entries: [for (final e in entries) BackupManifestEntry.of(e)],
    );
    return BackupBundle(manifest: manifest, entries: entries);
  }

  /// 文件名字清理：只保留最后一段，杜绝 `../` 之类。
  static String _safeFileName(String name) {
    final base = name.split(RegExp(r'[/\\]')).last;
    if (base.isEmpty || base == '.' || base == '..') {
      throw BackupFormatException('字体文件名不合法：$name');
    }
    return base;
  }
}
