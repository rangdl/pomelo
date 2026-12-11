import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 响度归一（让不同曲目听起来一样响）。
///
/// 音源之间的母带电平差异很大：同一张歌单里，响的曲子比安静的响一倍很常见。
/// 开了这个开关后，播放时会实时把每首歌的电平拉向同一目标，切歌不再忽大忽小。
///
/// **默认关闭**。原因：它会改变原始听感（`dynaudnorm` 有轻微压缩感），
/// 而大多数用户其实没被响度跳变困扰——默认打开等于替所有人做决定。
abstract final class LoudnessNormalization {
  /// 默认不启用。
  static const bool defaults = false;

  /// 设置项标题与说明，设置页与一键还原共用。
  static const String title = '响度归一';
  static const String subtitle = '让不同曲目的音量听起来一致（会轻微压缩动态）';
}

final loudnessNormalizationProvider =
    NotifierProvider<LoudnessNormalizationNotifier, bool>(
      LoudnessNormalizationNotifier.new,
    );

class LoudnessNormalizationNotifier extends Notifier<bool> {
  static const String _key = 'loudnessNormalization';

  @override
  bool build() =>
      ref.watch(settingsStoreProvider).read<bool>(_key) ??
      LoudnessNormalization.defaults;

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = LoudnessNormalization.defaults;
    await ref.read(settingsStoreProvider).removeKeys([_key]);
  }

  Future<void> set(bool value) async {
    if (value == state) return;
    state = value;
    await ref.read(settingsStoreProvider).patch({_key: value});
  }
}
