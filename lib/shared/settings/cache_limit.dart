import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../media/media_contract.dart';
import 'settings_store.dart';

/// 缓存上限选项（0 表示不限制）。
enum CacheLimitOption {
  unlimited(0, '不限制'),
  mb256(256, '256 MB'),
  mb512(512, '512 MB'),
  gb1(1024, '1 GB'),
  gb2(2048, '2 GB');

  const CacheLimitOption(this.megabytes, this.label);

  final int megabytes;
  final String label;

  int get bytes => megabytes * 1024 * 1024;
}

/// 启动时由 main() 注入已保存的上限，供 Notifier 初始化。
final cacheLimitInitializerProvider = Provider<CacheLimitOption>(
  (ref) => CacheLimitOption.unlimited,
);

class CacheLimitNotifier extends Notifier<CacheLimitOption> {
  @override
  CacheLimitOption build() => ref.watch(cacheLimitInitializerProvider);

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = CacheLimitOption.unlimited;
    await ref.read(settingsStoreProvider).removeKeys(['cacheLimitMb']);
  }

  Future<void> set(CacheLimitOption option) async {
    if (option == state) return;
    state = option;
    mediaRuntimeHooks?.applyCacheLimit(option.bytes);
    await ref.read(settingsStoreProvider).patch({
      'cacheLimitMb': option.megabytes,
    });
  }
}

final cacheLimitProvider =
    NotifierProvider<CacheLimitNotifier, CacheLimitOption>(
      CacheLimitNotifier.new,
    );

/// 从设置里还原缓存上限。
CacheLimitOption cacheLimitFromStore(SettingsStore store) {
  final mb = store.read<int>('cacheLimitMb') ?? 0;
  return CacheLimitOption.values.firstWhere(
    (option) => option.megabytes == mb,
    orElse: () => CacheLimitOption.unlimited,
  );
}
