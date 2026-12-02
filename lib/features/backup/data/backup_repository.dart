import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/storage/json_file_store.dart';
import '../domain/backup_manifest.dart';

/// 本地数据的打包/还原。只碰 appSupport 下的用户数据文件，不碰缓存与凭据。
///
/// 每个数据项都通过 [JsonFileStore] 读写（原子写 + .bak 回退），
/// 恢复时即使中途失败也不会写坏单个文件。
class BackupRepository {
  BackupRepository({required this.appVersion});

  final String appVersion;

  /// 远端固定备份文件名（只保留最新一份）。
  static const remoteFileName = 'pomelo-backup-latest.json';

  /// 远端备份固定放在该子目录下（相对 baseUrl）。
  static const remoteDir = 'pomelo';

  Future<Directory> _supportDir() => getApplicationSupportDirectory();

  Future<File> _file(String relative) async {
    final dir = await _supportDir();
    return File('${dir.path}${Platform.pathSeparator}$relative');
  }

  // ---- 导出 ----

  /// 按 [sections]（[BackupSection.key] 集合）收集数据，组装备份包。
  ///
  /// [includeCredentials] 为 true 时保留插件登录凭证（默认 false）。
  /// 默认剔除：备份通常传往第三方 WebDAV，凭据不该在用户不知情时离开本机。
  Future<BackupBundle> export(
    Set<String> sections, {
    bool includeCredentials = false,
  }) async {
    final data = <String, dynamic>{};

    for (final section in BackupSection.values) {
      if (!sections.contains(section.key)) continue;
      switch (section) {
        case BackupSection.settings:
          final settings = await _readJson('settings.json');
          if (settings is Map) {
            data[section.key] = _stripSecrets(
              Map<String, dynamic>.from(settings),
            );
          }
        case BackupSection.favorites:
          final v = await _readJson('favorites.json');
          if (v is List) data[section.key] = v;
        case BackupSection.history:
          final v = await _readJson('history.json');
          if (v is List) data[section.key] = v;
        case BackupSection.plugins:
          final v = await _readJson('plugins/plugins.json');
          if (v is List) {
            if (includeCredentials) {
              data[section.key] = v;
            } else {
              // 与 settings 同理：插件登录凭证（auth.credentials）是敏感数据，
              // 默认不随备份包上传到第三方 WebDAV。恢复后需重新登录，换取的
              // 是凭据不外泄。auth 置 null 而不是删键，保持记录结构一致。
              data[section.key] = [
                for (final e in v)
                  if (e is Map)
                    {...Map<String, dynamic>.from(e), 'auth': null}
                  else
                    e,
              ];
            }
          }
        case BackupSection.playback:
          final v = await _readJson('playback_state.json');
          if (v is Map) data[section.key] = v;
        case BackupSection.font:
          final font = await _readFont();
          if (font != null) data[section.key] = font;
      }
    }

    final manifest = BackupManifest(
      format: BackupBundle.currentFormat,
      createdAt: DateTime.now().toUtc(),
      appVersion: appVersion,
      os: Platform.operatingSystem,
      contains: data.keys.toList(),
    );
    return BackupBundle(manifest: manifest, sections: data);
  }

  // ---- 导入 ----

  /// 还原备份包内实际包含的数据项。未包含的项保持本地原样。
  ///
  /// 返回实际写入的 section key 列表。settings 会保留本地当前的 `webdav`
  /// 配置（备份里不含它），避免恢复后丢失 WebDAV 设置。
  ///
  /// 覆盖前会先把本次要改动的本地文件复制一份成 `*.pre-restore`，
  /// 给用户留后路（恢复是破坏性操作）。
  ///
  /// 返回每个 section 的实际结果：成功的进 [written]，写失败（磁盘满、权限等）
  /// 的进 [failed]。失败的 section 会从 `.pre-restore` 尽量还原，避免「半恢复」
  /// ——否则 UI 报「已恢复」但重启后数据并不在，用户无从知晓。
  Future<({List<String> written, List<String> failed})> import(
    BackupBundle bundle,
  ) async {
    final written = <String>[];
    final failed = <String>[];

    // 先确定本次会触碰的本地文件，统一做快照，再逐个覆盖。
    await _snapshotBeforeRestore(bundle);

    for (final section in BackupSection.values) {
      final value = bundle.sections[section.key];
      if (value == null) continue;
      var ok = false;
      switch (section) {
        case BackupSection.settings:
          if (value is Map) {
            final incoming = Map<String, dynamic>.from(value);
            final current = await _readJson('settings.json');
            final currentWebdav = current is Map ? current['webdav'] : null;
            final merged = _stripSecrets(incoming);
            // 恢复备份内容，但保留本地 WebDAV 配置（备份故意不含它）。
            final restored = <String, dynamic>{...merged};
            if (currentWebdav != null) restored['webdav'] = currentWebdav;
            ok = await _writeJson('settings.json', restored);
          }
        case BackupSection.favorites:
        case BackupSection.history:
        case BackupSection.plugins:
          if (value is List) {
            ok = await _writeJson(_pathFor(section), value);
          }
        case BackupSection.playback:
          if (value is Map) {
            ok = await _writeJson('playback_state.json', value);
          }
        case BackupSection.font:
          if (value is Map) {
            ok = await _writeFont(Map<String, dynamic>.from(value));
          }
      }
      (ok ? written : failed).add(section.key);
    }

    // 写失败的 section：从快照尽量还原，别让用户以为恢复了一部分。
    if (failed.isNotEmpty) {
      await _rollbackSections(failed);
      AppLogger.instance.error(
        LogModule.storage,
        '部分数据恢复失败，已回滚失败项',
        fields: {'written': written.join(','), 'failed': failed.join(',')},
      );
    } else {
      AppLogger.instance.info(
        LogModule.storage,
        '已从备份恢复数据',
        fields: {'sections': written.join(',')},
      );
    }
    return (written: written, failed: failed);
  }

  /// 恢复快照目录（相对 appSupport）。
  ///
  /// 快照必须与业务文件**分开放**：字体恢复会清空 `fonts/` 目录里所有文件，
  /// 如果快照也写在同一目录（`fonts/x.ttf.pre-restore`），会被一起删掉，
  /// 导致回滚时找不到快照——用户的自定义字体就此永久丢失。
  static const _snapshotDirName = 'backup_restore_tmp';

  Future<Directory> _snapshotDir() async {
    final dir = Directory(
      '${(await _supportDir()).path}${Platform.pathSeparator}$_snapshotDirName',
    );
    await dir.create(recursive: true);
    return dir;
  }

  /// 把指定 section 的本地文件从快照还原（尽力而为）。
  Future<void> _rollbackSections(List<String> sectionKeys) async {
    final snapRoot = await _snapshotDir();
    for (final key in sectionKeys) {
      final section = BackupSection.values.firstWhere(
        (s) => s.key == key,
        orElse: () => BackupSection.settings,
      );
      try {
        if (section == BackupSection.font) {
          final fontDir = Directory((await _file('fonts')).path);
          final snapDir = Directory(
            '${snapRoot.path}${Platform.pathSeparator}fonts',
          );
          if (!await snapDir.exists()) continue;
          await fontDir.create(recursive: true);
          // 先清掉恢复过程留下的半成品，再把快照放回去。
          await for (final entity in fontDir.list()) {
            if (entity is File) {
              try {
                await entity.delete();
              } catch (_) {
                // 忽略：个别文件删不掉不影响其余还原。
              }
            }
          }
          await for (final entity in snapDir.list()) {
            if (entity is File) {
              await entity.copy(
                '${fontDir.path}${Platform.pathSeparator}${entity.uri.pathSegments.last}',
              );
            }
          }
          continue;
        }
        final file = await _file(_pathFor(section));
        final snap = File(
          '${snapRoot.path}${Platform.pathSeparator}${section.key}',
        );
        if (await snap.exists()) {
          await snap.copy(file.path);
        }
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '回滚 section 失败',
          fields: {'section': key, 'kind': describeError(e)},
        );
      }
    }
  }

  /// 某个 section 对应的本地文件相对路径。
  String _pathFor(BackupSection section) => switch (section) {
    BackupSection.settings => 'settings.json',
    BackupSection.favorites => 'favorites.json',
    BackupSection.history => 'history.json',
    BackupSection.plugins => 'plugins/plugins.json',
    BackupSection.playback => 'playback_state.json',
    BackupSection.font => 'fonts', // 目录，单独处理
  };

  /// 恢复前把将被覆盖的本地文件复制为 `*.pre-restore`。
  ///
  /// 单文件复制失败不影响恢复流程（尽力而为），仅记录日志。
  Future<void> _snapshotBeforeRestore(BackupBundle bundle) async {
    final snapRoot = await _snapshotDir();
    // 清掉上一轮留下的快照，避免旧内容被误当成这次的回滚点。
    if (await snapRoot.exists()) {
      await for (final entity in snapRoot.list()) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {
          // 忽略：删不掉就覆盖写。
        }
      }
    }
    for (final section in BackupSection.values) {
      if (!bundle.sections.containsKey(section.key)) continue;
      try {
        if (section == BackupSection.font) {
          // 字体是目录：整目录复制到快照目录下的 fonts/。
          final dir = Directory((await _file('fonts')).path);
          if (!await dir.exists()) continue;
          final snapFontDir = Directory(
            '${snapRoot.path}${Platform.pathSeparator}fonts',
          );
          await snapFontDir.create(recursive: true);
          await for (final entity in dir.list()) {
            if (entity is File) {
              await entity.copy(
                '${snapFontDir.path}${Platform.pathSeparator}${entity.uri.pathSegments.last}',
              );
            }
          }
          continue;
        }
        final file = await _file(_pathFor(section));
        if (await file.exists()) {
          await file.copy(
            '${snapRoot.path}${Platform.pathSeparator}${section.key}',
          );
        }
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '恢复前快照失败（不影响恢复）',
          fields: {'section': section.key, 'kind': describeError(e)},
        );
      }
    }
  }

  // ---- 底层读写 ----

  Future<dynamic> _readJson(String relative) async {
    final store = JsonFileStore(await _file(relative));
    return store.read();
  }

  Future<bool> _writeJson(String relative, Object? data) async {
    final store = JsonFileStore(await _file(relative));
    return store.write(data);
  }

  /// 备份包不携带任何 WebDAV 凭据相关字段。
  Map<String, dynamic> _stripSecrets(Map<String, dynamic> settings) {
    final copy = Map<String, dynamic>.from(settings);
    copy.remove('webdav');
    return copy;
  }

  Future<Map<String, dynamic>?> _readFont() async {
    try {
      final dir = await _file('fonts');
      final fontDir = Directory(dir.path);
      if (!await fontDir.exists()) return null;
      await for (final entity in fontDir.list()) {
        if (entity is File) {
          final bytes = await entity.readAsBytes();
          return {
            'name': entity.uri.pathSegments.last,
            'base64': base64Encode(bytes),
          };
        }
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '读取自定义字体失败',
        fields: {'kind': describeError(e)},
      );
    }
    return null;
  }

  Future<bool> _writeFont(Map<String, dynamic> font) async {
    final name = font['name'] as String?;
    final b64 = font['base64'] as String?;
    if (name == null || b64 == null) return false;
    // 防目录穿越：字体名只允许是纯文件名。
    if (name.contains('/') || name.contains(r'\') || name == '..') {
      return false;
    }
    try {
      final dir = await _file('fonts');
      final fontDir = Directory(dir.path);
      await fontDir.create(recursive: true);
      final target = File('${fontDir.path}${Platform.pathSeparator}$name');

      // 先完整写入临时文件再 rename：写到一半失败时旧字体仍在，
      // 不会出现「清空了目录、新字体又没写成功」的净丢失。
      final tmp = File('${target.path}.restoring');
      await tmp.writeAsBytes(base64Decode(b64), flush: true);
      await tmp.rename(target.path);

      // 只删与本次目标不同的旧字体，保留一份（与 app_font 导入逻辑一致）。
      await for (final entity in fontDir.list()) {
        if (entity is! File) continue;
        final fileName = entity.uri.pathSegments.last;
        if (entity.path == target.path) continue;
        if (fileName.endsWith('.restoring')) continue;
        try {
          await entity.delete();
        } catch (_) {}
      }
      return true;
    } catch (e) {
      AppLogger.instance.error(
        LogModule.storage,
        '恢复字体失败',
        fields: {'name': name, 'kind': describeError(e)},
        exception: e,
      );
      return false;
    }
  }
}
