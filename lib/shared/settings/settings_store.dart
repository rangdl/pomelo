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

  /// 写盘暂停标记（备份恢复期间使用）。
  ///
  /// 恢复流程要好几秒：下载备份 + 逐项写盘。这期间任何 [patch]（切主题、
  /// 调音量、写搜索历史）都会把内存里的旧全量写回磁盘，覆盖刚恢复的
  /// settings，而恢复结果仍报告成功。恢复前 [suspendWrites]，结束后
  /// [resumeAndReload] 以磁盘为准重建内存副本。
  bool _suspended = false;

  /// 暂停期间累积的字段改动（恢复完成后与磁盘内容合并写一次）。
  ///
  /// 只记录**变更的键**而不是整份快照：恢复后的磁盘内容里可能有用户
  /// 暂停期间从未碰过的字段，用整份内存快照覆盖会把它们冲掉。
  final Map<String, dynamic> _pendingChanges = {};

  /// 合并写入一个或多个字段，并落盘。
  Future<void> patch(Map<String, dynamic> values) async {
    _data.addAll(values);
    if (_suspended) {
      // 只更新内存并记录改动键，不落盘；恢复结束后统一合并。
      _pendingChanges.addAll(values);
      return;
    }
    // 原子写入：失败（磁盘满/瞬时 IO 错误）时安排一次延迟重试，
    // 避免内存态与磁盘长期不一致、崩溃前最后一批设置丢失。
    final ok = await _store.write(_data);
    if (!ok) _scheduleRetry();
  }

  /// 暂停写盘（备份恢复开始前调用）。
  void suspendWrites() {
    _suspended = true;
    _retryTimer?.cancel();
  }

  /// 结束暂停：以磁盘内容为底，叠加暂停期间用户的改动，再落盘一次。
  ///
  /// 顺序很重要：先 reload（读到恢复后的新内容），再把暂停期间的改动覆盖
  /// 上去。反过来会丢掉用户的操作（被磁盘旧值覆盖）。
  ///
  /// 恢复失败也必须调用（放在 finally 里），否则设置会在整个进程生命周期内
  /// 只改内存不落盘。
  Future<void> resumeAndReload() async {
    _suspended = false;
    await reload();
    if (_pendingChanges.isEmpty) return;
    // null 表示「暂停期间删掉了这个键」，其余是改值。
    _pendingChanges.forEach((key, value) {
      if (value == null) {
        _data.remove(key);
      } else {
        _data[key] = value;
      }
    });
    _pendingChanges.clear();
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

  /// 当前所有键（只读快照）。用于判断哪些设置实际存在。
  Set<String> get keys => Set.unmodifiable(_data.keys);

  /// 删除若干键并落盘，返回**实际删掉**的键。
  ///
  /// 供「设置一键还原」使用。调用方必须传白名单筛过的键——这里不做保护，
  /// 以免把「哪些能删」的判断散落两处（见 `reset_defaults.dart`）。
  Future<List<String>> removeKeys(Iterable<String> keys) async {
    final removed = <String>[];
    for (final key in keys) {
      if (_data.remove(key) != null) removed.add(key);
    }
    if (removed.isEmpty) return removed;
    if (_suspended) {
      // 恢复期间不落盘；把删除也记进待写改动（null 表示删除）。
      for (final key in removed) {
        _pendingChanges[key] = null;
      }
      return removed;
    }
    final ok = await _store.write(_data);
    if (!ok) _scheduleRetry();
    return removed;
  }
}
