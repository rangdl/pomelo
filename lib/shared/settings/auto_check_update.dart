import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 「启动时自动检查更新」开关的持久化键。
const String kAutoCheckUpdateKey = 'autoCheckUpdate';

/// 启动时是否自动检查应用更新（默认关闭）。
///
/// 默认关：检查更新会访问外网，属于用户明确选择开启的行为。
final autoCheckUpdateProvider = NotifierProvider<AutoCheckUpdateNotifier, bool>(
  AutoCheckUpdateNotifier.new,
);

class AutoCheckUpdateNotifier extends Notifier<bool> {
  @override
  bool build() =>
      ref.watch(settingsStoreProvider).read<bool>(kAutoCheckUpdateKey) ?? false;

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = false;
    await ref.read(settingsStoreProvider).removeKeys([kAutoCheckUpdateKey]);
  }

  Future<void> set(bool value) async {
    if (value == state) return;
    state = value;
    await ref.read(settingsStoreProvider).patch({kAutoCheckUpdateKey: value});
  }
}
