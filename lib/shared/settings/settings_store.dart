import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../storage/json_file_store.dart';

/// 共享的设置存储（由 main() 启动时 open 后注入）。
final settingsStoreProvider = Provider<SettingsStore>(
  (ref) => throw UnimplementedError('settingsStoreProvider 需在启动时 override'),
);

/// `settings.json` 的底层读写：所有设置项合并存同一个 JSON 对象，
/// 避免不同设置互相覆盖。上层各 Notifier 通过 [SettingsStore.patch]
/// 只更新自己的字段。
class SettingsStore {
  SettingsStore._(this._store, this._data);

  final JsonFileStore _store;
  final Map<String, dynamic> _data;

  static const _fileName = 'settings.json';

  static Future<SettingsStore> open() async {
    final dir = await getApplicationSupportDirectory();
    final store = JsonFileStore(
      File('${dir.path}${Platform.pathSeparator}$_fileName'),
    );
    final raw = await store.read();
    final data = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    return SettingsStore._(store, data);
  }

  T? read<T>(String key) {
    final v = _data[key];
    return v is T ? v : null;
  }

  Timer? _retryTimer;

  /// 合并写入一个或多个字段，并落盘。
  Future<void> patch(Map<String, dynamic> values) async {
    _data.addAll(values);
    // 原子写入：失败（磁盘满/瞬时 IO 错误）时安排一次延迟重试，
    // 避免内存态与磁盘长期不一致、崩溃前最后一批设置丢失。
    final ok = await _store.write(_data);
    if (!ok) _scheduleRetry();
  }

  /// 写失败后 3 秒重试一次（以当前内存态为准，天然合并了期间的所有变更）。
  void _scheduleRetry() {
    if (_retryTimer?.isActive == true) return;
    _retryTimer = Timer(const Duration(seconds: 3), () async {
      final ok = await _store.write(_data);
      if (!ok) _scheduleRetry();
    });
  }

  /// 从磁盘重新加载全部设置，覆盖内存副本。
  ///
  /// 用于「外部改写了 settings.json」的场景（如备份恢复）：否则内存里的旧
  /// 全量会在下一次 [patch] 时把磁盘上的新内容覆盖掉。
  Future<void> reload() async {
    final raw = await _store.read();
    final data = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    _data
      ..clear()
      ..addAll(data);
  }
}
