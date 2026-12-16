import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 点击歌曲播放后是否自动进入播放页（默认开启，保持原有行为）。
///
/// 直接懒读 settings.json，无需在 main() 里注入初值；写入即持久化。
final openPlayerOnPlayProvider =
    NotifierProvider<OpenPlayerOnPlayNotifier, bool>(
      OpenPlayerOnPlayNotifier.new,
    );

class OpenPlayerOnPlayNotifier extends Notifier<bool> {
  static const String _key = 'openPlayerOnPlay';

  @override
  bool build() => ref.watch(settingsStoreProvider).read<bool>(_key) ?? true;

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    // 必须与 build() 的默认值一致：默认是开启，这里置 false 会让「一键还原」
    // 把默认开启的功能关掉，且下次启动又变回 true。
    state = true;
    await ref.read(settingsStoreProvider).removeKeys(['openPlayerOnPlay']);
  }

  Future<void> set(bool value) async {
    if (value == state) return;
    state = value;
    await ref.read(settingsStoreProvider).patch({_key: value});
  }
}
