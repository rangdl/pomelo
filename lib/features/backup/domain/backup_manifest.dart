/// WebDAV 备份包的结构。
///
/// 备份包是 **zip**，里面按功能分类放若干文件（见 [BackupEntry]），
/// 外加一份 `manifest.json` 描述包里有什么、每份文件多大、校验和是多少。
///
/// 为什么不像旧版那样把所有内容塞进一个 JSON：拆开后每类数据是一个独立
/// 文件，某一份损坏（或某类数据没选进范围）不影响其它文件，排查时也能
/// 一眼看出是哪类出了问题。压缩仍然只上传一个文件，保证「一次 PUT 即
/// 原子」的性质不变。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// 备份包内的一个文件条目。
///
/// [path] 是 zip 内的相对路径（统一用 `/`）；[section] 为 null 表示它
/// 不属于任何可勾选的备份范围（目前只有 manifest 自己）。
class BackupEntry {
  const BackupEntry({
    required this.path,
    required this.section,
    required this.bytes,
  });

  /// zip 内路径，如 `favorites.json`、`plugin-storage/xxx.json`。
  final String path;

  /// 所属备份范围（[BackupSection.key]），null 表示不参与范围勾选。
  final String? section;

  final List<int> bytes;

  int get size => bytes.length;

  /// 内容 SHA-256（十六进制），写进 manifest 供恢复时校验。
  String get sha256Hex => sha256.convert(bytes).toString();

  bool get isUtf8Text => path.endsWith('.json');
}

/// 备份包的 manifest。
///
/// 与旧版单 JSON 包的区别：旧版的 `contains` 是「有哪些 section」，
/// 这里额外记下**每个文件的路径、大小、校验和**，恢复时可以先逐文件校验
/// 再写回，避免把半个文件恢复进本地。
class BackupManifest {
  const BackupManifest({
    required this.format,
    required this.createdAt,
    required this.appVersion,
    required this.os,
    required this.entries,
  });

  /// 归档格式版本。
  ///
  /// 版本沿革：
  /// - `1`：旧版单 JSON 包，所有内容平铺在一个 JSON 里；
  /// - `2`：zip 包，按功能分文件，但收藏/历史不带 `id`（恢复时重新分配）；
  /// - `3`：收藏/历史带上 `tracks.id` / `position` / `playedAt`，恢复改成
  ///   **全量替换 + id 原样写回**，跨设备恢复后曲库与备份完全一致。
  /// - `4`：新增 `library` 范围（媒体库全量，含数字 id）；收藏与播放记录
  ///   分表；播放记录替代听歌统计；恢复改为全量替换 + 未勾选范围清空。
  /// - `5`：媒体库备份改为 schema v7 规范实体全量导出（artists / albums /
  ///   genres / artworks / file_sources / track_sources / track_variants /
  ///   lyrics / track_user_state / play_history / playlists /
  ///   playlist_items / playback_queue_items / playback_cursors / meta）。
  ///   扫描缓存 `files` 不进备份，恢复后重扫并按 path 重连文件来源；
  ///   `file_sources.credential_ref` 不导出（凭据留在本机钥匙串）。
  ///
  /// 旧版本格式（< 5）不再兼容，解码时直接拒绝。
  static const int currentFormat = 5;

  /// 生成时间（UTC）。
  final DateTime createdAt;

  /// 生成时的 App 版本（便于排查）。
  final String appVersion;

  /// 生成时的操作系统标识。
  final String os;

  /// 包里文件清单（不含 manifest 自身）。
  final List<BackupManifestEntry> entries;

  final int format;

  /// 包里实际包含的备份范围 key（去重、保持顺序）。
  List<String> get contains {
    final out = <String>[];
    for (final e in entries) {
      final s = e.section;
      if (s != null && !out.contains(s)) out.add(s);
    }
    return out;
  }

  Map<String, dynamic> toJson() => {
    'format': format,
    'kind': 'pomelo-backup-zip',
    'createdAt': createdAt.toUtc().toIso8601String(),
    'appVersion': appVersion,
    'os': os,
    'entries': [for (final e in entries) e.toJson()],
  };

  /// 编码为 UTF-8 JSON 字节。
  List<int> encode() =>
      utf8.encode(const JsonEncoder.withIndent('  ').convert(toJson()));

  static BackupManifest fromJson(Map<String, dynamic> json) {
    final rawEntries = json['entries'];
    return BackupManifest(
      format: (json['format'] as num?)?.toInt() ?? 0,
      createdAt:
          DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      appVersion: json['appVersion'] as String? ?? '',
      os: json['os'] as String? ?? '',
      entries: rawEntries is List
          ? [
              for (final e in rawEntries)
                if (e is Map)
                  BackupManifestEntry.fromJson(
                    Map<String, dynamic>.from(e.cast<dynamic, dynamic>()),
                  ),
            ]
          : const [],
    );
  }

  /// 从字节解析；格式非法或版本过高时抛 [BackupFormatException]。
  static BackupManifest decode(List<int> bytes) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw BackupFormatException('备份清单不是有效的 JSON：$e');
    }
    if (decoded is! Map) throw BackupFormatException('备份清单结构不正确');
    final map = Map<String, dynamic>.from(decoded.cast<dynamic, dynamic>());
    final manifest = fromJson(map);
    if (manifest.format > currentFormat) {
      throw BackupFormatException(
        '备份来自更新版本的 App（格式 ${manifest.format}），请升级后再恢复',
      );
    }
    if (manifest.format != currentFormat) {
      throw BackupFormatException(
        '备份格式 ${manifest.format} 已不再兼容（当前为 $currentFormat），无法恢复',
      );
    }
    return manifest;
  }
}

/// manifest 里的单个文件记录。
class BackupManifestEntry {
  const BackupManifestEntry({
    required this.path,
    required this.section,
    required this.size,
    required this.sha256,
  });

  final String path;
  final String? section;
  final int size;
  final String sha256;

  factory BackupManifestEntry.of(BackupEntry entry) => BackupManifestEntry(
    path: entry.path,
    section: entry.section,
    size: entry.size,
    sha256: entry.sha256Hex,
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    if (section != null) 'section': section,
    'size': size,
    'sha256': sha256,
  };

  static BackupManifestEntry fromJson(Map<String, dynamic> json) =>
      BackupManifestEntry(
        path: json['path'] as String? ?? '',
        section: json['section'] as String?,
        size: (json['size'] as num?)?.toInt() ?? 0,
        sha256: json['sha256'] as String? ?? '',
      );
}

/// 备份范围：每个 key 对应一类可独立勾选的用户数据。
///
/// 与旧版一致——范围勾选是用户能理解的概念，文件怎么拆是实现细节。
enum BackupSection {
  settings('settings', '设置'),
  library('library', '媒体库'),
  favorites('favorites', '收藏'),
  history('history', '播放记录'),
  plugins('plugins', '插件'),
  playback('playback', '播放队列'),
  font('font', '自定义字体');

  const BackupSection(this.key, this.label);

  final String key;
  final String label;

  /// 是否默认勾选（字体较大，默认不备）。
  bool get defaultSelected => this != BackupSection.font;

  /// 强制联动：勾选这些范围时必须同时勾选 [library]（它们的 `track_id`
  /// 指向媒体库数字 id）。
  static const Set<BackupSection> requiresLibrary = {
    BackupSection.favorites,
    BackupSection.history,
    BackupSection.playback,
  };

  static BackupSection? fromKey(String key) {
    for (final s in values) {
      if (s.key == key) return s;
    }
    return null;
  }
}

/// 备份数据本身：manifest + 若干文件。
class BackupBundle {
  const BackupBundle({required this.manifest, required this.entries});

  final BackupManifest manifest;
  final List<BackupEntry> entries;

  /// 包里实际包含的备份范围。
  List<String> get contains => manifest.contains;

  /// 按 [section] 取该类别下的全部条目（插件存储这类可能有多份文件）。
  List<BackupEntry> entriesOf(String section) => [
    for (final e in entries)
      if (e.section == section) e,
  ];

  /// 某范围在包里的记录数，供恢复范围弹层显示「收藏 · 128 首」。
  ///
  /// 只对数组形式的 section 有意义（收藏 / 历史 / 插件）；其它返回 null，
  /// UI 按「有内容」处理即可。
  int? countOf(String section) {
    final path = switch (BackupSection.fromKey(section)) {
      BackupSection.favorites => 'favorites.json',
      BackupSection.history => 'history.json',
      BackupSection.plugins => 'plugins.json',
      _ => null,
    };
    if (path == null) return null;
    final value = jsonOf(path);
    return value is List ? value.length : null;
  }

  /// 取指定路径的文件内容；不存在返回 null。
  List<int>? bytesOf(String path) {
    for (final e in entries) {
      if (e.path == path) return e.bytes;
    }
    return null;
  }

  /// 取指定路径的 UTF-8 文本（用于 JSON 文件）。
  String? textOf(String path) {
    final bytes = bytesOf(path);
    return bytes == null ? null : utf8.decode(bytes);
  }

  /// 取单个路径的 JSON（用于只有一份的类别）。
  ///
  /// 找不到或解析失败都返回 null——调用方按「该类别不在包里」处理。
  Object? jsonOf(String path) {
    final text = textOf(path);
    if (text == null) return null;
    try {
      return jsonDecode(text);
    } catch (_) {
      return null;
    }
  }

  /// 取单个路径的 JSON，且必须是 [T]。
  T? typedJsonOf<T>(String path) {
    final v = jsonOf(path);
    return v is T ? v : null;
  }

  static BackupBundle of(BackupManifest manifest, List<BackupEntry> entries) =>
      BackupBundle(manifest: manifest, entries: entries);

  /// 由「section → JSON 值」的映射构造备份包。
  ///
  /// 备份包落地时每个 section 都落一个 `<key>.json`，所以这里用同一套
  /// 路径规则；字体这类二进制内容仍需调用方自己构造 [BackupEntry]。
  /// 主要给测试与手工组包用，正式导出走 `BackupRepository.export`。
  factory BackupBundle.fromSections(
    Map<String, Object?> sections, {
    required List<String> contains,
    String appVersion = '',
    String os = '',
  }) {
    final entries = <BackupEntry>[];
    for (final key in contains) {
      final value = sections[key];
      if (value == null) continue;
      entries.add(
        BackupEntry(
          path: '$key.json',
          section: key,
          bytes: utf8.encode(jsonEncode(value)),
        ),
      );
    }
    return BackupBundle(
      manifest: BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: DateTime.now().toUtc(),
        appVersion: appVersion,
        os: os,
        entries: [for (final e in entries) BackupManifestEntry.of(e)],
      ),
      entries: entries,
    );
  }
}

/// 备份格式错误（供 UI 展示可读提示）。
class BackupFormatException implements Exception {
  BackupFormatException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 平台标识（写进 manifest，便于排查跨平台恢复问题）。
String currentPlatformName() => Platform.operatingSystem;
