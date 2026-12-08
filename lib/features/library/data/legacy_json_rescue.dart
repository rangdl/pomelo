import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../shared/logging/app_logger.dart';

/// 把「还留在旧 JSON 文件里」的用户数据救回库。
///
/// 背景（见 docs/pitfalls.md §13）：v0.6.0 起备份从 SQLite 导出，但插件记录
/// 与播放快照的**运行时读写**一直停在文件上，两边各说各话。除此之外，
/// `JsonToSqliteMigrator` 在迁移后把 `plugins.json` / `playback_state.json`
/// 改名成 `*.migrated-v1` 留档，而当时还在读这两个文件的插件仓库于是读到空——
/// 升到 v0.6.0 的用户插件列表会整批消失。
///
/// 现在读写都改成走库，这里负责把可能存在的历史数据补齐：
/// - **正式文件还在**（从没被归档，或其后又写了新的）：它才是最新状态；
/// - **只剩 `*.migrated-v1`**：迁移前那份全量，用来把被清空的列表救回来。
///
/// 只读不改名：留档文件原样保留，用户回退旧版本时仍能找到自己的数据。
class LegacyJsonRescue {
  const LegacyJsonRescue(this.appSupportDir);

  final Directory appSupportDir;

  /// 读取一组旧的插件记录；两处都没有可用数据时返回 null。
  ///
  /// 正式文件优先：它可能包含迁移之后的安装/卸载/登录，比留档新。
  Future<List<Map<String, dynamic>>?> readPlugins() async {
    final live = await _readList('plugins/plugins.json');
    if (live != null && live.isNotEmpty) return live;
    // 正式文件不存在或是空的：退回迁移前留下的全量留档。
    return _readList('plugins/plugins.json.migrated-v1');
  }

  /// 读取旧的播放快照；没有可用数据时返回 null。
  Future<Map<String, dynamic>?> readPlaybackSnapshot() async {
    final live = await _readMap('playback_state.json');
    if (live != null) return live;
    return _readMap('playback_state.json.migrated-v1');
  }

  /// 按 `JsonFileStore` 写的形态（可能包着 `{schemaVersion, data}`）或裸格式读一个列表。
  Future<List<Map<String, dynamic>>?> _readList(String relative) async {
    final raw = await _read(relative);
    final List<dynamic>? list;
    switch (raw) {
      case final List value:
        list = value;
      case {'items': final List items}:
        list = items;
      default:
        list = null;
    }
    if (list == null) return null;
    return [
      for (final item in list)
        if (item is Map)
          <String, dynamic>{for (final e in item.entries) '${e.key}': e.value},
    ];
  }

  Future<Map<String, dynamic>?> _readMap(String relative) async {
    final raw = await _read(relative);
    if (raw is! Map) return null;
    return <String, dynamic>{for (final e in raw.entries) '${e.key}': e.value};
  }

  Future<dynamic> _read(String relative) async {
    final file = File(p.join(appSupportDir.path, relative));
    if (!await file.exists()) return null;
    try {
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      // JsonFileStore 写的形态是 {schemaVersion, data}；留档文件保持原样。
      if (decoded is Map &&
          decoded['schemaVersion'] is int &&
          decoded.containsKey('data')) {
        return decoded['data'];
      }
      return decoded;
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '读取旧数据文件失败，跳过抢救',
        fields: {'file': relative, 'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }
}
