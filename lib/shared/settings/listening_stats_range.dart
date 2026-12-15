import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 统计页可选查看最近多少天。
const List<int> kStatsRangeDaysOptions = [7, 30, 90, 365];

/// 听歌统计查询范围（天），默认 7 天。
final listeningStatsRangeProvider =
    NotifierProvider<ListeningStatsRangeNotifier, int>(
      ListeningStatsRangeNotifier.new,
    );

class ListeningStatsRangeNotifier extends Notifier<int> {
  static const String _key = 'listeningStatsRangeDays';

  @override
  int build() {
    final stored = ref.watch(settingsStoreProvider).read<int>(_key);
    return kStatsRangeDaysOptions.contains(stored) ? stored! : 7;
  }

  Future<void> set(int days) async {
    if (!kStatsRangeDaysOptions.contains(days) || days == state) return;
    state = days;
    await ref.read(settingsStoreProvider).patch({_key: days});
  }
}
