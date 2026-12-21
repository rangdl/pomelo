import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/storage/json_file_store.dart';
import '../../filesource/data/file_source_config.dart';
import '../../library/data/database.dart';
import '../domain/backup_manifest.dart';
import 'library_backup_sections.dart';

/// 本地数据的打包/还原。
///
/// 数据分三类，读写方式不同（见 `docs/local-library-plan.md` §8）：
/// - **收藏 / 历史 / 插件 / 播放快照**：在 SQLite 里，经 [LibraryBackupSections]
///   导出成 JSON；
/// - **设置 / 插件存储 / 字体**：appSupport 下的文件。
///
/// 打包后按功能分类，**每类一个文件**（见 [BackupArchive] 的路径约定），
/// 最后由 [BackupArchive] 压成一个 zip 上传。
class BackupRepository {
  BackupRepository({
    required this.appVersion,
    LibraryDatabase? database,
    LibraryBackupSections? library,
  }) : _library =
           library ??
           (database == null ? null : LibraryBackupSections(database));

  final String appVersion;

  /// SQLite 侧的 section 读写。为 null 时四个库内 section 视为不可用。
  final LibraryBackupSections? _library;

  /// 远端固定备份文件名（只保留最新一份）。
  ///
  /// 改成 `.zip` 是因为包内容不再是单个 JSON。旧版 `.json` 仍然保留读取
  /// 路径（见 [legacyRemoteFileName]），升级后旧备份不会白丢。
  static const remoteFileName = 'pomelo-backup-latest.zip';

  /// 旧版本用的单 JSON 备份名。恢复时作为兜底读取。
  static const legacyRemoteFileName = 'pomelo-backup-latest.json';

  /// 远端备份固定放在该子目录下（相对 baseUrl）。
  static const remoteDir = 'pomelo';

  // ---- 包内文件路径（与 [BackupArchive] 的文档保持一致）----

  /// 设置。
  static const settingsPath = 'settings.json';

  /// 媒体库。
  static const libraryPath = 'library.json';

  /// 收藏。
  static const favoritesPath = 'favorites.json';

  /// 播放记录。
  static const historyPath = 'history.json';

  /// 播放快照。
  static const playbackPath = 'playback.json';

  /// 插件记录。
  static const pluginsPath = 'plugins.json';

  /// 插件自身的持久化键值（一个插件一个文件）。
  static const pluginStorageDir = 'plugin-storage';

  /// 自定义字体（原始二进制）。
  static const fontsDir = 'fonts';

  Future<Directory> _supportDir() => getApplicationSupportDirectory();

  Future<File> _file(String relative) async {
    final dir = await _supportDir();
    return File('${dir.path}${Platform.pathSeparator}$relative');
  }

  // ---- 导出 ----

  /// 按 [sections]（[BackupSection.key] 集合）收集数据，组装成备份包。
  ///
  /// [includeCredentials] 为 true 时保留插件登录凭证（默认 false）。
  /// 默认剔除：备份通常传往第三方 WebDAV，凭据不该在用户不知情时离开本机。
  Future<BackupBundle> export(
    Set<String> sections, {
    bool includeCredentials = false,
  }) async {
    final entries = <BackupEntry>[];

    void put(String path, BackupSection section, Object? data) {
      if (data == null) return;
      entries.add(
        BackupEntry(
          path: path,
          section: section.key,
          bytes: utf8.encode(_jsonText(data)),
        ),
      );
    }

    for (final section in BackupSection.values) {
      if (!sections.contains(section.key)) continue;
      switch (section) {
        case BackupSection.settings:
          final settings = await _readJson(settingsPath);
          if (settings is Map) {
            put(
              settingsPath,
              section,
              _stripSecrets(Map<String, dynamic>.from(settings)),
            );
          }
        case BackupSection.library:
          final library = _library;
          if (library != null) {
            final payload = await library.exportLibrary();
            // library.json 里也带插件记录（供整库恢复用）；默认同样脱敏，
            // 否则插件凭证会绕过 plugins section 的 includeCredentials 开关。
            final plugins = payload['plugins'];
            if (!includeCredentials && plugins is List) {
              payload['plugins'] = [
                for (final e in plugins)
                  if (e is Map) {...Map<String, dynamic>.from(e), 'auth': null},
              ];
            }
            // 文件源配置里的密码/Token 同样默认脱敏：旧版本可能把它们写在
            // config_json 里，导出时必须剥掉，不能随备份包上传到第三方。
            final fileSources = payload['file_sources'];
            if (!includeCredentials && fileSources is List) {
              payload['file_sources'] = [
                for (final e in fileSources)
                  if (e is Map)
                    {
                      ...Map<String, dynamic>.from(e),
                      'configJson': FileSourceConfig.stripSensitive(
                        '${e['configJson'] ?? ''}',
                      ),
                    }
                  else
                    e,
              ];
            }
            put(libraryPath, section, payload);
          }
        case BackupSection.favorites:
          final library = _library;
          if (library != null) {
            put(favoritesPath, section, await library.exportFavorites());
          }
        case BackupSection.history:
          final library = _library;
          if (library != null) {
            put(historyPath, section, await library.exportHistory());
          }
        case BackupSection.plugins:
          final library = _library;
          if (library == null) break;
          final v = await library.exportPlugins();
          if (includeCredentials) {
            put(pluginsPath, section, v);
          } else {
            // 与 settings 同理：插件登录凭证（auth.credentials）是敏感数据，
            // 默认不随备份包上传到第三方 WebDAV。恢复后需重新登录，换取的
            // 是凭据不外泄。auth 置 null 而不是删键，保持记录结构一致。
            put(pluginsPath, section, [
              for (final e in v) {...e, 'auth': null},
            ]);
          }
          // 插件自己的 KV 存储一并备份：不备份的话，换设备恢复插件后
          // 插件保存的状态（各类偏好、缓存标记）会整批消失。
          entries.addAll(await _exportPluginStorage(section));
        case BackupSection.playback:
          final library = _library;
          if (library != null) {
            put(playbackPath, section, await library.exportPlayback());
          }
        case BackupSection.font:
          final font = await _exportFont(section);
          if (font != null) entries.add(font);
      }
    }

    final manifest = BackupManifest(
      format: BackupManifest.currentFormat,
      createdAt: DateTime.now().toUtc(),
      appVersion: appVersion,
      os: Platform.operatingSystem,
      entries: [for (final e in entries) BackupManifestEntry.of(e)],
    );
    return BackupBundle(manifest: manifest, entries: entries);
  }

  /// 插件 KV 存储：`plugins/storage/<base64url(id)>.json` 逐个收进来。
  ///
  /// 只收 `*.json` 且大小写正常的普通文件；读失败的单份跳过并记日志，
  /// 不让一个坏文件毁掉整次备份。
  Future<List<BackupEntry>> _exportPluginStorage(BackupSection section) async {
    final out = <BackupEntry>[];
    try {
      final dir = Directory((await _file('plugins/storage')).path);
      if (!await dir.exists()) return out;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (!name.endsWith('.json')) continue;
        if (!_isSafePluginFileName(name)) continue;
        try {
          out.add(
            BackupEntry(
              path: '$pluginStorageDir/$name',
              section: section.key,
              bytes: await entity.readAsBytes(),
            ),
          );
        } catch (e) {
          AppLogger.instance.warn(
            LogModule.storage,
            '备份时读取插件存储失败，已跳过该文件',
            fields: {'file': name, 'kind': describeError(e)},
          );
        }
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '备份插件存储目录失败',
        fields: {'kind': describeError(e)},
      );
    }
    return out;
  }

  /// 插件存储文件名白名单：`PluginStorage.fileNameFor` 用 base64url 生成，
  /// 只可能是 `[A-Za-z0-9_-]+.json`。这里拒绝其它形状，避免把目录里的
  /// 意外文件（或路径穿越名）带进备份。
  static bool _isSafePluginFileName(String name) {
    if (!name.endsWith('.json')) return false;
    final stem = name.substring(0, name.length - '.json'.length);
    if (stem.isEmpty || stem.length > 512) return false;
    return RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(stem);
  }

  /// 字体：读原始字节，不再 base64（体积约少三分之一）。
  Future<BackupEntry?> _exportFont(BackupSection section) async {
    try {
      final fontDir = Directory((await _file(fontsDir)).path);
      if (!await fontDir.exists()) return null;
      await for (final entity in fontDir.list()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name.isEmpty || name.contains('/') || name == '..') continue;
        return BackupEntry(
          path: '$fontsDir/$name',
          section: section.key,
          bytes: await entity.readAsBytes(),
        );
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

  // ---- 导入 ----

  /// 还原备份包内实际包含的数据项。
  ///
  /// 语义是「勾选即全量恢复，不勾选即清空」：
  /// - [sections] 为 null 时按包内实际包含的全部范围恢复；
  /// - 勾选且包内有的范围：清空本地对应数据后完整写入；
  /// - 未勾选的范围：清空本地数据；
  /// - 包内没有、但被勾选的范围：跳过（不写、不清）。
  ///
  /// 返回每个 section 的实际结果：成功的进 [written]，写失败（磁盘满、权限等）
  /// 的进 [failed]。失败的 section 会从 `.pre-restore` 尽量还原。
  Future<({List<String> written, List<String> failed})> import(
    BackupBundle bundle, {
    Set<String>? sections,
  }) async {
    final written = <String>[];
    final failed = <String>[];
    final present = bundle.contains.toSet();
    var selected = sections ?? present;
    // 强制联动：收藏 / 播放记录 / 播放队列的 track_id 指向媒体库。
    // UI 的预勾选可以被用户取消，这里是最后一道防线——少了媒体库，
    // 下游恢复要么违反外键，要么留下悬空引用。
    final needsLibrary = BackupSection.requiresLibrary.any(
      (s) => selected.contains(s.key),
    );
    if (needsLibrary && present.contains(BackupSection.library.key)) {
      selected = {...selected, BackupSection.library.key};
    }
    final target = present.intersection(selected);

    // 先确定本次会触碰的本地文件，统一做快照，再逐个覆盖。
    await _snapshotBeforeRestore(bundle, sections: selected);

    for (final section in BackupSection.values) {
      if (!target.contains(section.key)) continue;
      var ok = false;
      switch (section) {
        case BackupSection.settings:
          final value = bundle.typedJsonOf<Map>(settingsPath);
          if (value != null) {
            final incoming = Map<String, dynamic>.from(
              value.cast<dynamic, dynamic>(),
            );
            final current = await _readJson(settingsPath);
            final currentWebdav = current is Map ? current['webdav'] : null;
            final merged = _stripSecrets(incoming);
            // 恢复备份内容，但保留本地 WebDAV 配置（备份故意不含它）。
            final restored = <String, dynamic>{...merged};
            if (currentWebdav != null) restored['webdav'] = currentWebdav;
            ok = await _writeJson(settingsPath, restored);
          }
        case BackupSection.library:
          final value = bundle.typedJsonOf<Map>(libraryPath);
          final library = _library;
          if (library != null && value != null) {
            try {
              await library.importLibrary(
                Map<String, dynamic>.from(value.cast<dynamic, dynamic>()),
              );
              ok = true;
            } catch (e) {
              AppLogger.instance.warn(
                LogModule.storage,
                '恢复媒体库失败',
                fields: {'kind': describeError(e)},
              );
            }
          }
        case BackupSection.favorites:
          final value = bundle.typedJsonOf<List>(favoritesPath);
          final library = _library;
          if (library != null && value != null) {
            try {
              await library.importFavorites(value);
              ok = true;
            } catch (e) {
              AppLogger.instance.warn(
                LogModule.storage,
                '恢复收藏失败',
                fields: {'kind': describeError(e)},
              );
            }
          }
        case BackupSection.history:
          final value = bundle.typedJsonOf<List>(historyPath);
          final library = _library;
          if (library != null && value != null) {
            try {
              await library.importHistory(value);
              ok = true;
            } catch (e) {
              AppLogger.instance.warn(
                LogModule.storage,
                '恢复播放记录失败',
                fields: {'kind': describeError(e)},
              );
            }
          }
        case BackupSection.plugins:
          final library = _library;
          final value = bundle.typedJsonOf<List>(pluginsPath);
          if (library != null && value != null) {
            try {
              await library.importPlugins(value);
              // 插件记录写成功再把它们的 KV 存储放回去；顺序反了会出现
              // 「存储已写、插件却没恢复」的孤儿文件。
              await _importPluginStorage(bundle);
              ok = true;
            } catch (e) {
              AppLogger.instance.warn(
                LogModule.storage,
                '恢复 plugins 失败',
                fields: {'kind': describeError(e)},
              );
            }
          }
        case BackupSection.playback:
          final value = bundle.typedJsonOf<Map>(playbackPath);
          final library = _library;
          if (library != null && value != null) {
            try {
              await library.importPlayback(
                Map<String, dynamic>.from(value.cast<dynamic, dynamic>()),
              );
              ok = true;
            } catch (e) {
              AppLogger.instance.warn(
                LogModule.storage,
                '恢复播放快照失败',
                fields: {'kind': describeError(e)},
              );
            }
          }
        case BackupSection.font:
          ok = await _importFonts(bundle);
      }
      (ok ? written : failed).add(section.key);
    }

    // 未勾选的范围清空本地数据，使设备状态与备份一致。
    for (final section in BackupSection.values) {
      if (selected.contains(section.key)) continue;
      await _clearUnselected(section);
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

  /// 清空未勾选范围的本地数据。
  Future<void> _clearUnselected(BackupSection section) async {
    final library = _library;
    switch (section) {
      case BackupSection.settings:
        // 设置不参与「未勾选清空」：本地设置保留（备份不含 webdav 等）。
        return;
      case BackupSection.library:
      case BackupSection.favorites:
      case BackupSection.history:
      case BackupSection.plugins:
      case BackupSection.playback:
        if (library != null) {
          try {
            await library.clearSection(section.key);
          } catch (e) {
            AppLogger.instance.warn(
              LogModule.storage,
              '清空未勾选范围失败',
              fields: {'section': section.key, 'kind': describeError(e)},
            );
          }
        }
      case BackupSection.font:
        try {
          final fontDir = Directory((await _file(fontsDir)).path);
          if (await fontDir.exists()) {
            await for (final entity in fontDir.list()) {
              if (entity is File) await entity.delete();
            }
          }
        } catch (_) {}
    }
  }

  /// 把包内的插件 KV 存储写回 `plugins/storage/`。
  ///
  /// 只覆盖包里出现的插件文件，不动其它插件——备份里没勾插件时不会进到这里，
  /// 勾了但某个插件没有存储文件时也不会凭空清空它的本地存储。
  Future<void> _importPluginStorage(BackupBundle bundle) async {
    final dir = Directory((await _file('plugins/storage')).path);
    await dir.create(recursive: true);
    for (final entry in bundle.entriesOf(BackupSection.plugins.key)) {
      if (!entry.path.startsWith('$pluginStorageDir/')) continue;
      final name = entry.path.substring(pluginStorageDir.length + 1);
      if (!_isSafePluginFileName(name)) continue;
      final target = File('${dir.path}${Platform.pathSeparator}$name');
      // 先写临时文件再 rename：写一半失败时旧存储仍在。
      final tmp = File('${target.path}.restoring');
      await tmp.writeAsBytes(entry.bytes, flush: true);
      await tmp.rename(target.path);
    }
  }

  /// 字体恢复：清空 `fonts/` 后写入包内字体（只会有一份）。
  Future<bool> _importFonts(BackupBundle bundle) async {
    final fonts = bundle.entriesOf(BackupSection.font.key);
    if (fonts.isEmpty) return false;
    final entry = fonts.first;
    final name = entry.path.substring(fontsDir.length + 1);
    if (name.isEmpty || name.contains('/') || name == '..') return false;
    try {
      final fontDir = Directory((await _file(fontsDir)).path);
      await fontDir.create(recursive: true);
      final target = File('${fontDir.path}${Platform.pathSeparator}$name');

      // 先完整写入临时文件再 rename：写到一半失败时旧字体仍在，
      // 不会出现「清空了目录、新字体又没写成功」的净丢失。
      final tmp = File('${target.path}.restoring');
      await tmp.writeAsBytes(entry.bytes, flush: true);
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

  /// 把指定 section 的本地数据从快照还原（尽力而为）。
  ///
  /// 库内 section（收藏/历史/插件/快照）从 `library.json` 快照回写；
  /// 字体与插件存储目录仍从文件快照复制。
  Future<void> _rollbackSections(List<String> sectionKeys) async {
    final snapRoot = await _snapshotDir();
    // 只回滚真正失败的那几项。
    //
    // 原来无条件调 `library.restoreSnapshot(...)`，而它恢复的是全部四个
    // section——只失败「字体」时，用户刚刚成功恢复的收藏、历史、插件、
    // 播放也会被一起退回旧状态，等于恢复了又撤销。
    final libraryKeys = sectionKeys
        .where(
          (k) =>
              k == BackupSection.library.key ||
              k == BackupSection.favorites.key ||
              k == BackupSection.history.key ||
              k == BackupSection.plugins.key ||
              k == BackupSection.playback.key,
        )
        .toSet();
    final library = _library;
    if (library != null && libraryKeys.isNotEmpty) {
      final snapFile = File(
        '${snapRoot.path}${Platform.pathSeparator}$_librarySnapshotName',
      );
      if (await snapFile.exists()) {
        try {
          final decoded = jsonDecode(await snapFile.readAsString());
          if (decoded is Map) {
            await library.restoreSnapshot(<String, dynamic>{
              for (final e in decoded.entries) '${e.key}': e.value,
            }, only: libraryKeys);
          }
        } catch (e) {
          AppLogger.instance.warn(
            LogModule.storage,
            '从库快照回滚失败',
            fields: {'kind': describeError(e)},
          );
        }
      }
    }
    for (final key in sectionKeys) {
      final section = BackupSection.values.firstWhere(
        (s) => s.key == key,
        orElse: () => BackupSection.settings,
      );
      switch (section) {
        case BackupSection.font:
          await _restoreDirSnapshot(
            snapRoot: snapRoot,
            dirName: fontsDir,
            targetRelative: fontsDir,
          );
        case BackupSection.plugins:
          await _restoreDirSnapshot(
            snapRoot: snapRoot,
            dirName: _pluginStorageSnapshotDir,
            targetRelative: 'plugins/storage',
          );
        default:
          break;
      }
    }
  }

  /// 快照里插件存储目录的文件夹名。
  ///
  /// 不能直接用 `plugins/storage` 或 `plugin-storage`：前者会把快照写进
  /// 真实目录（回滚时被自己的清理逻辑删掉），后者与备份包内路径同名，
  /// 排查时容易混淆。用 `plugin_storage_snapshot` 一眼能认出是快照。
  static const _pluginStorageSnapshotDir = 'plugin_storage_snapshot';

  /// 用一个目录快照覆盖回目标目录（尽力而为）。
  Future<void> _restoreDirSnapshot({
    required Directory snapRoot,
    required String dirName,
    required String targetRelative,
  }) async {
    try {
      final snapDir = Directory(
        '${snapRoot.path}${Platform.pathSeparator}$dirName',
      );
      if (!await snapDir.exists()) return;
      final target = Directory((await _file(targetRelative)).path);
      await target.create(recursive: true);
      // 先清掉恢复过程留下的半成品，再把快照放回去。
      await for (final entity in target.list()) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {
            // 忽略：个别文件删不掉不影响其余还原。
          }
        }
      }
      await for (final entity in snapDir.list()) {
        if (entity is! File) continue;
        await entity.copy(
          '${target.path}${Platform.pathSeparator}${entity.uri.pathSegments.last}',
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '回滚目录失败',
        fields: {'dir': dirName, 'kind': describeError(e)},
      );
    }
  }

  /// 快照目录里的库数据文件名。
  static const _librarySnapshotName = 'library.json';

  /// 恢复前把将被覆盖的本地数据留一份回滚点。
  ///
  /// - 库内 section 统一导出成一个 `library.json`（按 section 过滤）；
  /// - 字体与插件存储目录整目录复制。
  ///
  /// 单文件复制失败不影响恢复流程（尽力而为），仅记录日志。
  ///
  /// [sections] 是**本次实际要恢复的范围**（已与包内容求过交集）：只给
  /// 会被改动的部分做快照，没被选中的范围不该出现在回滚点里。
  Future<void> _snapshotBeforeRestore(
    BackupBundle bundle, {
    required Set<String> sections,
  }) async {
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

    final library = _library;
    const librarySections = {
      BackupSection.library,
      BackupSection.favorites,
      BackupSection.history,
      BackupSection.plugins,
      BackupSection.playback,
    };
    final touchedLibrary = librarySections.any((s) => sections.contains(s.key));
    if (library != null && touchedLibrary) {
      try {
        final snapshot = await library.snapshot();
        await File(
          '${snapRoot.path}${Platform.pathSeparator}$_librarySnapshotName',
        ).writeAsString(jsonEncode(snapshot), flush: true);
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.storage,
          '恢复前导出库快照失败（不影响恢复）',
          fields: {'kind': describeError(e)},
        );
      }
    }

    if (sections.contains(BackupSection.font.key)) {
      await _snapshotDirInto(
        snapRoot: snapRoot,
        sourceRelative: fontsDir,
        dirName: fontsDir,
        section: BackupSection.font.key,
      );
    }
    if (sections.contains(BackupSection.plugins.key)) {
      await _snapshotDirInto(
        snapRoot: snapRoot,
        sourceRelative: 'plugins/storage',
        dirName: _pluginStorageSnapshotDir,
        section: BackupSection.plugins.key,
      );
    }
  }

  /// 把一个目录整目录复制进快照目录。
  Future<void> _snapshotDirInto({
    required Directory snapRoot,
    required String sourceRelative,
    required String dirName,
    required String section,
  }) async {
    try {
      final dir = Directory((await _file(sourceRelative)).path);
      if (!await dir.exists()) return;
      final snapDir = Directory(
        '${snapRoot.path}${Platform.pathSeparator}$dirName',
      );
      await snapDir.create(recursive: true);
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        await entity.copy(
          '${snapDir.path}${Platform.pathSeparator}${entity.uri.pathSegments.last}',
        );
      }
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '恢复前快照失败（不影响恢复）',
        fields: {'section': section, 'kind': describeError(e)},
      );
    }
  }

  // ---- 底层读写 ----

  /// 紧凑 JSON 文本（备份包里不追求可读性，宁可省体积）。
  static String _jsonText(Object data) => jsonEncode(data);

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
}
