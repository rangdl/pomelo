import '../../../shared/logging/app_logger.dart';

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../library/data/database.dart';
import '../../library/data/legacy_json_rescue.dart';
import '../domain/plugin_definition.dart';
import '../domain/plugin_record.dart';
import '../domain/source_keys.dart';
import '../runtime/plugin_storage.dart';
import '../runtime/pomelo_plugin_runtime.dart';

/// 检查更新的结果。
class PluginUpdateResult {
  const PluginUpdateResult({
    required this.source,
    required this.version,
    this.log,
  });

  /// 新版本源码
  final String source;
  final String version;

  /// 更新说明（LX 脚本可提供）
  final String? log;
}

/// 基于 SQLite 的插件仓库（`library.sqlite` 的 `plugins` 表）。
///
/// 历史上这里是 `plugins.json` 文件。改成库表是为了让「备份」与「运行时」
/// 读同一份数据：曾经备份从库表导出、运行时却读写文件，两边各说各话，
/// 结果备份里的插件段永远是空的（见 docs/pitfalls.md §13）。
class PluginRepository {
  PluginRepository._(this._db);

  final LibraryDatabase _db;
  final List<PluginRecord> _plugins = [];

  /// 本次启动是否因插件体系升级清空过旧记录（用于提示用户重新导入）。
  bool clearedLegacy = false;

  /// 加载失败后的只读保护：为 true 时所有写操作被跳过，避免用空列表覆盖磁盘。
  bool _writeProtected = false;

  /// 被跳过的损坏记录数（加载时统计，供 UI 提示）。
  int _skippedRecords = 0;

  bool get writeProtected => _writeProtected;

  int get skippedRecords => _skippedRecords;

  List<PluginRecord> get plugins => List.unmodifiable(_plugins);

  /// 进程级单例（多次 open 共享同一份内存副本）。
  ///
  /// 之前 main()、_recordLogEnvironment、provider 各 open 一份，任一实例 save
  /// 都整表覆盖：旧实例 save 可能把新状态写回覆盖掉。这里统一成单例，
  /// 写永远只有一份来源。备份恢复后配合 `resetInstance` 让下次 open 重读库。
  static Future<PluginRepository>? _instance;

  static Future<PluginRepository> open() => _instance ??= _open();

  /// 丢弃当前单例（备份恢复改写插件表后调用，下次 open 会重读库）。
  static void resetInstance() => _instance = null;

  /// 库实例由启动流程注入，避免与 `LibraryDatabase.open()` 各开一条连接
  /// （同一文件双连接在 SQLite 下会因为写锁互相等待）。
  static void attachDatabase(LibraryDatabase db) => _attached = db;

  static LibraryDatabase? _attached;

  static Future<PluginRepository> _open() async {
    final db = _attached ?? await LibraryDatabase.open();
    final store = PluginRepository._(db);
    await store._load();
    return store;
  }

  static Map<String, dynamic>? _decodeMap(String text) {
    if (text.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return <String, dynamic>{
          for (final e in decoded.entries) '${e.key}': e.value,
        };
      }
    } catch (_) {
      // 损坏的 JSON 视为无内容。
    }
    return null;
  }

  Future<void> _load() async {
    try {
      final rows = await (_db.select(
        _db.plugins,
      )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
      // 库里没有插件，但磁盘上还留着旧的 plugins.json（或它的 .migrated-v1
      // 留档）：说明这份数据从没进过库，先救回来再继续。
      //
      // 这一步同时修好了一个旧 bug：v0.6.0 的迁移把 plugins.json 改名成
      // .migrated-v1，而当时的插件仓库只认正式文件名，用户升级后插件列表
      // 会整批消失（见 docs/pitfalls.md §13）。
      //
      // 只抢救一次：库表建起来之后打上标记。否则用户主动删光插件、而旧文件
      // 还在时，下次启动会把删掉的插件又变出来。
      if (rows.isEmpty && !await _legacyRescueDone()) {
        await _markLegacyRescueDone();
        final rescued = await _rescueFromLegacyFile();
        if (rescued != null) {
          _plugins
            ..clear()
            ..addAll(rescued);
          await _save();
          return;
        }
      }
      // 插件体系已升级：旧记录（带 kind 字段）不再兼容，清空后要求重新导入。
      if (rows.any((r) => _decodeMap(r.payload)?.containsKey('kind') == true)) {
        _plugins.clear();
        clearedLegacy = true;
        await _save();
        return;
      }
      // 逐条解析：单条记录损坏（例如 id 不是字符串）只跳过这一条，
      // 不能牵连整批——整批失败会让 _plugins 留空，下一次任何写操作
      // 都会把空列表覆盖回库，用户的插件列表就此丢失。
      final parsed = <PluginRecord>[];
      var failed = 0;
      for (final row in rows) {
        final map = _decodeMap(row.payload);
        if (map == null) {
          failed++;
          continue;
        }
        try {
          parsed.add(PluginRecord.fromJson(map));
        } catch (e) {
          failed++;
          AppLogger.instance.warn(
            LogModule.plugin,
            '跳过损坏的插件记录',
            fields: {
              'index': '${parsed.length + failed - 1}',
              'kind': describeError(e),
            },
            exception: e,
          );
        }
      }
      // 有记录但一条都没解析出来：几乎一定是库里结构整体损坏，
      // 进入只读保护，避免后续写操作把用户数据清空。
      if (rows.isNotEmpty && parsed.isEmpty) {
        _markBroken('全部 ${rows.length} 条插件记录解析失败');
        return;
      }
      // 老数据没有 origin（或旧的 official）：按 id 前缀就近归类，
      // 插件下次加载时再按实际兼容路线上报覆盖。
      for (final p in parsed) {
        p.origin ??= p.id.startsWith('lx:')
            ? PluginOrigin.lx
            : PluginOrigin.musicfree;
      }
      _plugins
        ..clear()
        ..addAll(parsed);
      if (failed > 0) _skippedRecords = failed;
    } catch (e) {
      _markBroken(describeError(e));
    }
  }

  /// 是否已经做过「从旧 JSON 抢救插件」这一步。
  static const String _rescuedMetaKey = 'plugins_legacy_rescued';

  Future<bool> _legacyRescueDone() async {
    final row = await (_db.select(
      _db.meta,
    )..where((m) => m.key.equals(_rescuedMetaKey))).getSingleOrNull();
    return row != null;
  }

  Future<void> _markLegacyRescueDone() async {
    await _db
        .into(_db.meta)
        .insertOnConflictUpdate(
          MetaCompanion.insert(key: _rescuedMetaKey, value: '1'),
        );
  }

  /// 从旧 `plugins.json`（或 `.migrated-v1` 留档）里读回插件记录。
  ///
  /// 只在库里一条插件都没有时调用：正常升级的用户数据已经在库里，
  /// 这条路径只服务「数据从没进过库」的历史状态。
  Future<List<PluginRecord>?> _rescueFromLegacyFile() async {
    final dir = await getApplicationSupportDirectory();
    final entries = await LegacyJsonRescue(dir).readPlugins();
    if (entries == null || entries.isEmpty) return null;
    // 带 kind 字段的是更早一代的格式，交给下面的兼容分支处理。
    if (entries.any((e) => e.containsKey('kind'))) return null;
    final parsed = <PluginRecord>[];
    for (final entry in entries) {
      try {
        parsed.add(PluginRecord.fromJson(entry));
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.plugin,
          '抢救旧插件记录时跳过损坏的一条',
          fields: {'kind': describeError(e)},
          exception: e,
        );
      }
    }
    if (parsed.isEmpty) return null;
    for (final p in parsed) {
      p.origin ??= p.id.startsWith('lx:')
          ? PluginOrigin.lx
          : PluginOrigin.musicfree;
    }
    AppLogger.instance.info(
      LogModule.plugin,
      '已从旧的 plugins.json 抢救插件记录',
      fields: {'count': '${parsed.length}'},
    );
    return parsed;
  }

  /// 进入只读保护：加载失败后禁止任何写操作，防止用空列表覆盖磁盘。
  void _markBroken(String reason) {
    _writeProtected = true;
    AppLogger.instance.error(
      LogModule.plugin,
      '插件列表加载失败，已进入只读保护（不会覆盖磁盘上的 plugins.json）',
      fields: {'reason': reason},
    );
  }

  Future<void> _save() async {
    if (_writeProtected) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '插件列表处于只读保护，跳过本次写入',
        fields: {'count': '${_plugins.length}'},
      );
      return;
    }
    try {
      // 整表替换：插件数量是个位数到几十，删了重写比逐条 diff 更简单，
      // 也不会因为漏删留下「已卸载但仍存在」的残行。position 取列表下标，
      // 用户的拖动排序因此随写随存。
      await _db.transaction(() async {
        await _db.delete(_db.plugins).go();
        for (final (index, p) in _plugins.indexed) {
          await _db
              .into(_db.plugins)
              .insert(
                PluginsCompanion.insert(
                  id: p.id,
                  payload: jsonEncode(p.toJson()),
                  enabled: Value(p.enabled),
                  position: Value(index),
                ),
              );
        }
      });
    } catch (e) {
      AppLogger.instance.error(
        LogModule.plugin,
        '插件列表写入失败（磁盘满或库损坏），本次改动仅存在于内存',
        fields: {'count': '${_plugins.length}', 'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 更新已有插件时，这些用户设置必须原样保留。
  ///
  /// 抽成纯函数便于测试：插件更新只应替换脚本与元信息，不能把用户
  /// 配置的启用状态、兜底开关、手动音源标识冲掉。
  static PluginRecord mergeUserSettings(
    PluginRecord next, {
    PluginRecord? existing,
  }) {
    if (existing == null) return next;
    return PluginRecord(
      id: next.id,
      name: next.name,
      platform: next.platform,
      version: next.version,
      description: next.description,
      author: next.author,
      enabled: existing.enabled,
      source: next.source,
      supportedMethods: next.supportedMethods,
      sourceKeys: next.sourceKeys,
      qualitys: next.qualitys,
      srcUrl: next.srcUrl,
      updateLog: next.updateLog,
      allowFallback: existing.allowFallback,
      disableResolve: existing.disableResolve,
      origin: next.origin,
      userSourceKeys: existing.userSourceKeys,
      supportedSearchTypes: next.supportedSearchTypes,
      defaultSearchType: next.defaultSearchType,
      cacheControl: next.cacheControl,
      hints: next.hints,
      // 变量定义随插件走（更新后可能新增/删除变量），但用户填的值必须保留。
      userVariableDefs: next.userVariableDefs,
      userVariables: existing.userVariables,
      format: next.format,
      apiVersion: next.apiVersion,
      minHostVersion: next.minHostVersion,
      permissions: next.permissions,
      capabilities: next.capabilities,
      sources: next.sources,
      settingsSchema: next.settingsSchema,
      settings: PomeloDefinition.mergeSettings(
        existing.settings,
        next.settingsSchema,
      ),
      loginMethods: next.loginMethods,
      // 登录凭证与插件更新无关，始终保留。
      auth: existing.auth,
      homepage: next.homepage,
      icon: next.icon,
      changelogUrl: next.changelogUrl,
    );
  }

  /// 安装插件（自有格式与 LX 脚本统一入口，格式自动识别）。
  ///
  /// 同 id 视为更新：替换源码与元信息，保留用户的启用状态与兜底开关。
  Future<PluginRecord> install(String source, {String? fallbackName}) async {
    final loaded = await probe(source, name: fallbackName ?? 'plugin');
    var platform = loaded.platform.trim();
    if (loaded.isLxCompat && (platform.isEmpty || platform == 'plugin')) {
      platform = 'LX: ${loaded.sourceKeys.join(", ")}';
    }
    if (platform.isEmpty) platform = fallbackName ?? 'unknown';

    // PM：先按规范校验声明，失败不落库。
    PomeloDefinition? definition;
    if (loaded.isPm) {
      definition = PomeloDefinition.from(
        loaded,
        hostVersion: PomeloPluginRuntime.hostVersion,
      );
      if (definition.warning != null) {
        AppLogger.instance.warn(
          LogModule.plugin,
          definition.warning!,
          fields: {'plugin': definition.id},
        );
      }
    }

    final format = loaded.isPm
        ? PluginFormat.pm
        : (loaded.isLxCompat ? PluginFormat.lx : PluginFormat.musicfree);
    final id =
        definition?.id ?? (loaded.isLxCompat ? 'lx:$platform' : platform);
    final displayName = definition?.name ?? platform;
    final existingIndex = _plugins.indexWhere((p) => p.id == id);
    final existing = existingIndex >= 0 ? _plugins[existingIndex] : null;

    final alertLog = loaded.updateAlert?['log'];
    // 类型只看实际走的兼容路线，与是否内置预装无关。
    final origin = loaded.isPm
        ? PluginOrigin.pm
        : (loaded.isLxCompat ? PluginOrigin.lx : PluginOrigin.musicfree);
    final record = mergeUserSettings(
      PluginRecord(
        id: id,
        name: displayName,
        platform: definition?.sources.isNotEmpty == true
            ? definition!.sources.first.name
            : platform,
        version: definition?.version ?? loaded.version,
        description: definition?.description ?? loaded.description,
        author: definition?.author ?? loaded.author,
        // 新装插件默认不参与兜底：用户按需在插件设置或兜底链里显式开启。
        allowFallback: false,
        origin: origin,
        source: source,
        // 方法清单只认运行时反射结果：PM 的 capabilities 是功能分组，
        // 不能当成方法名用；反射结果才是插件当前真正导出的方法。
        supportedMethods: loaded.supportedMethods,
        // 音源标识完全采用插件自报的值，宿主不再按 platform 名推断。
        sourceKeys: definition != null
            ? [for (final s in definition.sources) s.key]
            : loaded.sourceKeys,
        qualitys: definition != null
            ? {for (final s in definition.sources) s.key: s.qualities}
            : loaded.qualitys,
        srcUrl: definition?.updateUrl ?? loaded.srcUrl,
        updateLog: (alertLog is String && alertLog.trim().isNotEmpty)
            ? alertLog.trim()
            : null,
        supportedSearchTypes:
            definition?.searchTypes ?? loaded.supportedSearchTypes,
        defaultSearchType:
            definition?.defaultSearchType ?? loaded.defaultSearchType,
        cacheControl: loaded.cacheControl,
        hints: loaded.hints,
        userVariableDefs: loaded.userVariables,
        format: format,
        apiVersion: definition?.apiVersion ?? loaded.apiVersion,
        minHostVersion: definition?.minHostVersion ?? loaded.minHostVersion,
        permissions: definition?.permissions ?? loaded.permissions,
        capabilities: definition?.capabilities ?? loaded.capabilities,
        sources: definition?.sources ?? loaded.sources,
        settingsSchema: definition?.settingsSchema ?? loaded.settingsSchema,
        settings: PomeloDefinition.mergeSettings(
          existing?.settings ?? const {},
          definition?.settingsSchema ?? loaded.settingsSchema,
        ),
        loginMethods: definition?.loginMethods ?? loaded.loginMethods,
        auth: existing?.auth,
        homepage: definition?.homepage,
        icon: definition?.icon,
        changelogUrl: definition?.changelogUrl,
      ),
      existing: existing,
    );

    if (existingIndex >= 0) {
      _plugins[existingIndex] = record;
    } else {
      _plugins.add(record);
    }
    await _save();
    return record;
  }

  /// 从网络地址下载并安装插件（自有格式与 LX 脚本统一识别）。
  Future<PluginRecord> installFromUrl(String url) async {
    final source = await downloadForInstall(url);
    final base = _nameFromUrl(url);
    return install(source, fallbackName: base);
  }

  /// 下载并做基础内容校验，返回脚本源码（供安装预览使用）。
  Future<String> downloadForInstall(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      throw StateError('请输入 http(s) 开头的脚本地址');
    }
    final source = await _download(uri.toString());
    if (source.trim().isEmpty) throw StateError('下载内容为空');

    final head = source.length > 512 ? source.substring(0, 512) : source;
    final headLower = head.toLowerCase();
    if (headLower.contains('<!doctype html') || headLower.contains('<html')) {
      throw StateError('该地址返回的是网页而非脚本');
    }
    return source;
  }

  static String _nameFromUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    final last = (uri == null || uri.pathSegments.isEmpty)
        ? 'plugin'
        : uri.pathSegments.last;
    final name = last.replaceAll(
      RegExp(r'\.(js|txt)$', caseSensitive: false),
      '',
    );
    return name.isEmpty ? 'plugin' : name;
  }

  /// 用运行时加载插件，反射元信息后立即释放实例。
  Future<PluginLoadResult> probe(
    String source, {
    String name = 'plugin',
    Map<String, dynamic> userVariables = const {},
  }) async {
    final runtime = await PomeloPluginRuntime.create();
    try {
      return await runtime.loadPlugin(
        source,
        name: name,
        // 安装探测按规范固定 10s：探测只需要跑完顶层代码与声明。
        initTimeout: const Duration(seconds: 10),
        userVariables: userVariables,
      );
    } finally {
      await runtime.dispose();
    }
  }

  /// 检查更新：从 `srcUrl` 拉取最新源码并比对版本。
  ///
  /// 没有更新地址、或内容与已安装版本一致时返回 null。
  Future<PluginUpdateResult?> checkUpdate(PluginRecord plugin) async {
    final url = plugin.srcUrl?.trim();
    if (url == null || url.isEmpty) return null;

    final source = await _download(url);
    // 更新地址可能只是发布页/仓库首页：给出明确提示，让用户去浏览器打开。
    final head = source.length > 512 ? source.substring(0, 512) : source;
    final headLower = head.toLowerCase();
    if (headLower.contains('<!doctype html') || headLower.contains('<html')) {
      throw StateError('该更新地址返回的是网页而非脚本，请使用「在浏览器打开更新地址」');
    }

    final loaded = await probe(source, name: plugin.platform);

    if (loaded.isPm) {
      final definition = PomeloDefinition.from(
        loaded,
        hostVersion: PomeloPluginRuntime.hostVersion,
      );
      if (definition.version == plugin.version) return null;
      return PluginUpdateResult(
        source: source,
        version: definition.version,
        // 优先展示插件自带的本次更新说明，旧插件没有该字段时退回简介。
        log:
            definition.updateLog ??
            (definition.description.isEmpty ? null : definition.description),
      );
    }

    if (loaded.isLxCompat) {
      // LX 脚本的版本号常不更新，内容变化即视为更新。
      if (source.trim() == plugin.source.trim()) return null;
      final alertLog = loaded.updateAlert?['log'];
      return PluginUpdateResult(
        source: source,
        version: loaded.version.isEmpty ? plugin.version : loaded.version,
        log: (alertLog is String && alertLog.trim().isNotEmpty)
            ? alertLog.trim()
            : '检测到脚本内容更新',
      );
    }

    if (loaded.version.trim() == plugin.version.trim()) return null;
    return PluginUpdateResult(
      source: source,
      version: loaded.version,
      log: loaded.description.isEmpty ? null : loaded.description,
    );
  }

  Future<String> _download(String url) async {
    final client = HttpClient();
    // 更新检查不能无限挂起：连接 15s、读取 30s，最多 5MB。
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.userAgentHeader, 'pomelo');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != 200) {
        throw StateError('下载失败: HTTP ${response.statusCode}');
      }
      final length = response.contentLength;
      if (length > 5 * 1024 * 1024) {
        throw StateError('文件过大（${length ~/ 1024} KB），已取消');
      }
      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(const Duration(seconds: 30));
      if (bytes.length > 5 * 1024 * 1024) {
        throw StateError('文件过大，已取消');
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      client.close();
    }
  }

  /// 忽略更新提示（清除 updateLog 角标）。
  Future<void> clearUpdateLog(String id) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'clearUpdateLog');
    p.updateLog = null;
    await _save();
  }

  Future<void> setEnabled(String id, bool enabled) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setEnabled');
    p.enabled = enabled;
    await _save();
  }

  /// 是否允许其它插件缺音源时调用本插件。
  Future<void> setAllowFallback(String id, bool allow) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setAllowFallback');
    p.allowFallback = allow;
    await _save();
  }

  /// 禁用/恢复本插件自身取链（禁用后直接走同音源兜底）。
  Future<void> setDisableResolve(String id, bool disabled) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setDisableResolve');
    p.disableResolve = disabled;
    await _save();
  }

  Future<void> remove(String id) async {
    _plugins.removeWhere((e) => e.id == id);
    await _save();
    // 卸载即清理持久化数据，避免残留 token/游标。
    await PluginStorage.deleteFor(id);
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    if (newIndex > oldIndex) newIndex -= 1;
    final item = _plugins.removeAt(oldIndex);
    _plugins.insert(newIndex, item);
    await _save();
  }

  /// 以「最终位置」移动插件（newIndex 已完成源位置修正，不再二次调整）。
  ///
  /// Flutter 新版 `onReorderItem` 回调给出的 newIndex 已是最终下标，用这个入口
  /// 避免再次 `newIndex -= 1` 导致往下拖动时错位。
  Future<void> moveTo(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _plugins.length) return;
    final item = _plugins.removeAt(oldIndex);
    _plugins.insert(newIndex.clamp(0, _plugins.length), item);
    await _save();
  }

  List<PluginRecord> get enabledPlugins =>
      _plugins.where((p) => p.enabled).toList();

  /// 可为指定音源 key 提供播放链接的兜底插件。
  ///
  /// 匹配用 [effectiveSourceKeys] 而非原始 `sourceKeys`：老数据里存的是
  /// platform 显示名（音源标识不规范），需要用户手动指定才能参与兜底。
  /// 结果按 [orderedIds] 给出的顺序排列，其余按安装顺序跟在后面。
  List<PluginRecord> fallbackCandidates(
    String sourceKey, {
    String? excludeId,
    List<String> orderedIds = const [],
  }) {
    final matched = _plugins
        .where(
          (p) =>
              p.enabled &&
              p.allowFallback &&
              p.canProvideMediaSource &&
              !p.disableResolve &&
              p.id != excludeId &&
              (!p.isPm || p.isSharedSourceKey(sourceKey)) &&
              effectiveSourceKeys(p).contains(sourceKey),
        )
        .toList();
    if (orderedIds.isEmpty) return matched;

    // 兜底链里明确排过序的排在前面，未列出的保持安装顺序接在后面。
    // 老版本的链里存的是 platform 显示名而不是 id，id 对不上时
    // 用 platform 再试一次，避免升级后整条链形同虚设。
    final rank = <String, int>{};
    for (final (i, key) in orderedIds.indexed) {
      rank.putIfAbsent(key, () => i);
    }
    int? rankOf(PluginRecord p) => rank[p.id] ?? rank[p.platform];

    final inChain = matched.where((p) => rankOf(p) != null).toList()
      ..sort((a, b) => rankOf(a)!.compareTo(rankOf(b)!));
    final rest = matched.where((p) => rankOf(p) == null);
    return [...inChain, ...rest];
  }

  /// 老记录没有 origin 或曾被打成已废弃的 `official` 时，按 id 前缀就近归类；
  /// 真正的类型会在下次加载插件时按实际兼容路线上报覆盖。
  Future<void> normalizeOrigins() async {
    var changed = false;
    for (final p in _plugins) {
      if (p.isPm) continue;
      final expected = p.id.startsWith('lx:')
          ? PluginOrigin.lx
          : PluginOrigin.musicfree;
      if (p.origin != expected) {
        p.origin = expected;
        changed = true;
      }
    }
    if (changed) await _save();
  }

  /// 更新用户手动指定的音源 key（传 null/空 表示恢复自动推断）。
  Future<void> setUserSourceKeys(String id, List<String>? keys) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setUserSourceKeys');
    p.userSourceKeys = (keys == null || keys.isEmpty) ? null : keys;
    await _save();
  }

  /// 更新插件变量（`env.userVariables` 的内容）。
  ///
  /// 只保留非空值：清空某项等同恢复插件默认行为，避免把空串注入脚本
  /// 覆盖掉插件自身写的默认值。
  Future<void> setUserVariables(String id, Map<String, String> values) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setUserVariables');
    p.userVariables = {
      for (final entry in values.entries)
        if (entry.key.trim().isNotEmpty && entry.value.trim().isNotEmpty)
          entry.key.trim(): entry.value.trim(),
    };
    await _save();
  }

  /// 保存 PM 设置值（按 schema 校验转型后落库）。
  Future<void> setSettings(String id, Map<String, dynamic> values) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setSettings');
    p.settings = PomeloDefinition.sanitizeSettings(p.settingsSchema, values);
    await _save();
  }

  /// 保存登录凭证（宿主托管，不进入设置表单）。
  Future<void> setAuth(
    String id, {
    required Map<String, dynamic> credentials,
    Map<String, dynamic>? profile,
  }) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'setAuth');
    p.auth = {
      'credentials': credentials,
      'profile': profile ?? const <String, dynamic>{},
      'loggedAt': DateTime.now().millisecondsSinceEpoch,
    };
    await _save();
  }

  /// 退出登录：清除凭证。
  Future<void> clearAuth(String id) async {
    final p = _findById(id);
    if (p == null) return _warnMissing(id, 'clearAuth');
    p.auth = null;
    await _save();
  }

  /// 按 id 查插件；不存在返回 null（并发删除/恢复备份后调用方不应崩）。
  PluginRecord? _findById(String id) {
    final i = _plugins.indexWhere((e) => e.id == id);
    return i >= 0 ? _plugins[i] : null;
  }

  /// 记录一次「插件已不存在」的告警（多为扫码登录回调与删除/备份恢复并发）。
  void _warnMissing(String id, String op) {
    AppLogger.instance.warn(
      LogModule.plugin,
      '插件已不存在，忽略本次操作',
      fields: {'id': id, 'op': op},
    );
  }
}
