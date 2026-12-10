import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 首页推荐歌单与榜单的上下顺序。
enum HomeSectionOrder {
  /// 推荐歌单在前（默认，保持原有观感）。
  sheetsFirst,

  /// 榜单在前：很多音乐 App 把榜单放在更显眼的顶部。
  toplistsFirst;

  const HomeSectionOrder();

  String get label => switch (this) {
    HomeSectionOrder.sheetsFirst => '推荐歌单在前',
    HomeSectionOrder.toplistsFirst => '榜单在前',
  };
}

/// 首页区块顺序设置（持久化到 settings.json 的 `homeSectionOrder`）。
///
/// 直接懒读设置文件，无需在 main() 注入初值；写入即落盘。
final homeSectionOrderProvider =
    NotifierProvider<HomeSectionOrderNotifier, HomeSectionOrder>(
      HomeSectionOrderNotifier.new,
    );

class HomeSectionOrderNotifier extends Notifier<HomeSectionOrder> {
  static const String _key = 'homeSectionOrder';

  @override
  HomeSectionOrder build() {
    final raw = ref.watch(settingsStoreProvider).read<String>(_key);
    return HomeSectionOrder.values.firstWhere(
      (o) => o.name == raw,
      orElse: () => HomeSectionOrder.sheetsFirst,
    );
  }

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = HomeSectionOrder.sheetsFirst;
    await ref.read(settingsStoreProvider).removeKeys(['homeSectionOrder']);
  }

  Future<void> set(HomeSectionOrder order) async {
    if (order == state) return;
    state = order;
    await ref.read(settingsStoreProvider).patch({_key: order.name});
  }
}
