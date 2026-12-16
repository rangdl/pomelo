import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 插件持久化存储错误（对应 JS 侧的 `STORAGE_ERROR`）。
class PluginStorageException implements Exception {
  const PluginStorageException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 单插件的持久化键值存储。
///
/// 一个插件一个 JSON 文件，整表常驻内存，写入立即落盘（同步）。
/// 只在插件 worker Isolate 内创建和使用，存储目录由主 Isolate 传入；
/// 卸载插件时通过 [deleteFor] 清理文件。
class PluginStorage {
  PluginStorage(Directory root, String pluginId, {this.onWarn})
    : _file = File('${root.path}/${fileNameFor(pluginId)}') {
    try {
      root.createSync(recursive: true);
    } catch (_) {
      // 目录创建失败不在这里抛：后续读写会失败并转成 STORAGE_ERROR。
    }
  }

  static const int maxKeyLength = 128;
  static const int maxKeys = 512;
  static const int maxValueBytes = 256 * 1024;
  static const int maxTotalBytes = 1024 * 1024;

  final File _file;
  final void Function(String)? onWarn;
  Map<String, dynamic>? _data;

  /// 用 base64url 编码插件 id 作为文件名，避免路径分隔符与保留字符。
  static String fileNameFor(String pluginId) {
    final encoded = base64Url.encode(utf8.encode(pluginId)).replaceAll('=', '');
    return '$encoded.json';
  }

  /// 把旧 id 的存储文件改名到新 id（目标已存在时不动）。
  ///
  /// 旧版本用过插件自报的 id 作文件名；现在统一用宿主分配的稳定 id
  /// （`PluginRecord.id`）。迁移失败不阻塞加载，旧文件留在原处。
  static void migrateFile(
    Directory root, {
    required String from,
    required String to,
  }) {
    if (from.isEmpty || to.isEmpty || from == to) return;
    try {
      final source = File('${root.path}/${fileNameFor(from)}');
      final target = File('${root.path}/${fileNameFor(to)}');
      if (source.existsSync() && !target.existsSync()) {
        source.renameSync(target.path);
      }
    } catch (_) {
      // 忽略：最坏情况是旧存储不再被读到，不影响插件运行。
    }
  }

  /// 删除某个插件的存储文件（插件卸载时调用，主 Isolate 可用）。
  static Future<void> deleteFor(String pluginId) async {
    final support = await getApplicationSupportDirectory();
    final file = File(
      '${support.path}/plugins/storage/${fileNameFor(pluginId)}',
    );
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 清理失败不影响卸载主流程。
    }
  }

  bool has(String key) => _load().containsKey(key);

  dynamic get(String key) => _load()[key];

  List<String> keys() => _load().keys.toList(growable: false);

  void set(String key, dynamic value) {
    _checkKey(key);
    final data = _load();
    if (!data.containsKey(key) && data.length >= maxKeys) {
      throw const PluginStorageException('存储键数量已达上限（$maxKeys）');
    }
    _checkValue(value);
    final next = Map<String, dynamic>.from(data)..[key] = value;
    _checkTotal(next);
    data[key] = value;
    _flush(data);
  }

  bool remove(String key) {
    _checkKey(key);
    final data = _load();
    if (!data.containsKey(key)) return false;
    data.remove(key);
    _flush(data);
    return true;
  }

  void clear() {
    _load().clear();
    try {
      if (_file.existsSync()) _file.deleteSync();
    } catch (_) {
      // 删除失败时内存已清空，后续写入会覆盖旧文件。
    }
  }

  Map<String, dynamic> _load() {
    final cached = _data;
    if (cached != null) return cached;
    if (!_file.existsSync()) return _data = <String, dynamic>{};
    try {
      final raw = _file.readAsStringSync();
      if (raw.trim().isEmpty) return _data = <String, dynamic>{};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('根节点不是对象');
      }
      return _data = decoded.cast<String, dynamic>();
    } catch (e) {
      onWarn?.call('存储文件损坏，已忽略并重建：$e');
      _quarantine();
      return _data = <String, dynamic>{};
    }
  }

  /// 把损坏文件改名留存，方便排查，不阻塞插件继续运行。
  void _quarantine() {
    try {
      _file.renameSync(
        '${_file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}',
      );
    } catch (_) {
      // 改名失败也无妨：下次写入会覆盖。
    }
  }

  void _flush(Map<String, dynamic> data) {
    final text = jsonEncode(data);
    final tmp = File('${_file.path}.tmp');
    try {
      tmp.writeAsStringSync(text, flush: true);
      if (_file.existsSync()) _file.deleteSync();
      tmp.renameSync(_file.path);
    } catch (_) {
      try {
        _file.writeAsStringSync(text, flush: true);
      } catch (e) {
        throw PluginStorageException('写入存储失败：$e');
      } finally {
        try {
          if (tmp.existsSync()) tmp.deleteSync();
        } catch (_) {
          // 忽略临时文件清理失败。
        }
      }
    }
  }

  void _checkKey(String key) {
    if (key.isEmpty) {
      throw const PluginStorageException('key 不能为空');
    }
    if (key.length > maxKeyLength) {
      throw const PluginStorageException('key 长度不能超过 $maxKeyLength');
    }
    for (final code in key.codeUnits) {
      if (code < 0x20) {
        throw const PluginStorageException('key 不能包含控制字符');
      }
    }
  }

  void _checkValue(dynamic value) {
    String text;
    try {
      text = jsonEncode(value);
    } catch (_) {
      throw const PluginStorageException('value 必须是 JSON 可序列化值');
    }
    if (utf8.encode(text).length > maxValueBytes) {
      throw const PluginStorageException('单个值超过 ${maxValueBytes ~/ 1024}KB 限制');
    }
  }

  void _checkTotal(Map<String, dynamic> data) {
    if (utf8.encode(jsonEncode(data)).length > maxTotalBytes) {
      throw const PluginStorageException('存储总量超过 1MB 限制');
    }
  }
}
