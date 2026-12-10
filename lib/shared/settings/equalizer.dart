import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/equalizer.dart';
import 'settings_store.dart';

/// 均衡器的持久化配置。
///
/// 存储形态是 `settings.json` 里的一个对象：
/// ```json
/// { "equalizer": { "enabled": true, "gains": [...], "preset": "rock" } }
/// ```
/// 用一个嵌套对象而不是三个平铺键，是因为 [SettingsStore.patch] 按整份 JSON
/// 重写，嵌套对象一次写完整，不会出现「开了开关但增益还是旧的」半更新状态。
class EqualizerConfig {
  const EqualizerConfig({
    this.enabled = false,
    this.gains = kEqualizerFlatGains,
    this.presetKey,
  });

  /// 默认关闭：均衡器改变音色，不应在用户没要求时悄悄生效。
  static const EqualizerConfig defaults = EqualizerConfig();

  final bool enabled;

  /// 10 段增益（dB），长度恒为 10。
  final List<double> gains;

  /// 当前预设的 key；null 表示自定义（或用户手调后不再匹配任何预设）。
  final String? presetKey;

  EqualizerConfig copyWith({
    bool? enabled,
    List<double>? gains,
    String? presetKey,
    bool clearPreset = false,
  }) {
    return EqualizerConfig(
      enabled: enabled ?? this.enabled,
      gains: gains ?? this.gains,
      presetKey: clearPreset ? null : (presetKey ?? this.presetKey),
    );
  }

  /// 从 [SettingsStore] 读取并做完全防御式解析。
  ///
  /// 任何字段缺失、类型不对、长度不对、数值越界，都退回安全默认值而不是抛
  /// 异常——备份恢复可能带来旧版本或手改过的 `settings.json`，不能让一个
  /// 字段把整个播放流程带崩。
  static EqualizerConfig fromStore(SettingsStore store) {
    final raw = store.read<dynamic>('equalizer');
    return fromJson(raw);
  }

  /// 解析逻辑本体，与 [SettingsStore] 解耦，方便单测覆盖各种损坏输入。
  static EqualizerConfig fromJson(Object? raw) {
    if (raw is! Map) return defaults;
    final map = Map<String, dynamic>.from(raw);

    final enabled = map['enabled'] == true;
    final rawGains = map['gains'];
    final gains = normalizeGains(rawGains is List ? rawGains : null);
    final rawPreset = map['preset'];
    final presetKey = rawPreset is String && rawPreset.isNotEmpty
        ? rawPreset
        : null;

    // 预设 key 与增益不一致时以增益为准，丢弃不可信的 key。
    final preset = EqualizerPreset.fromKey(presetKey);
    final consistentPreset =
        preset != null && EqualizerPreset.match(gains) == preset
        ? presetKey
        : null;

    return EqualizerConfig(
      enabled: enabled,
      gains: gains,
      presetKey: consistentPreset,
    );
  }

  /// 序列化为写入 `settings.json` 的对象。
  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'gains': gains,
    if (presetKey != null) 'preset': presetKey,
  };
}

/// 启动时由 main() 注入；未 override 时用默认值（单测/纯逻辑场景）。
final equalizerConfigInitializerProvider = Provider<EqualizerConfig>(
  (ref) => EqualizerConfig.defaults,
);

class EqualizerConfigNotifier extends Notifier<EqualizerConfig> {
  @override
  EqualizerConfig build() => ref.watch(equalizerConfigInitializerProvider);

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = EqualizerConfig.defaults;
    await ref.read(settingsStoreProvider).removeKeys(['equalizer']);
  }

  Future<void> set(EqualizerConfig config) async {
    state = config;
    await ref.read(settingsStoreProvider).patch({'equalizer': config.toJson()});
  }
}

final equalizerConfigProvider =
    NotifierProvider<EqualizerConfigNotifier, EqualizerConfig>(
      EqualizerConfigNotifier.new,
    );
