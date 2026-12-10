import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 播放页歌词的对齐方式。
///
/// 只影响播放页的歌词滚动区，不影响控制中心/锁屏的歌词。
enum LyricAlignment {
  left('左对齐', TextAlign.left),
  center('居中', TextAlign.center),
  right('右对齐', TextAlign.right);

  const LyricAlignment(this.label, this.textAlign);

  final String label;

  /// 对应的 [TextAlign]；渲染层直接取用，避免再多一层 switch。
  final TextAlign textAlign;

  /// 默认居中：与改动前的行为一致，老用户升级后无感。
  static const LyricAlignment defaults = LyricAlignment.center;

  static LyricAlignment fromName(String? name) => LyricAlignment.values
      .firstWhere((m) => m.name == name, orElse: () => defaults);
}

final lyricAlignmentProvider =
    NotifierProvider<LyricAlignmentNotifier, LyricAlignment>(
      LyricAlignmentNotifier.new,
    );

class LyricAlignmentNotifier extends Notifier<LyricAlignment> {
  static const String _key = 'lyricAlignment';

  @override
  LyricAlignment build() => LyricAlignment.fromName(
    ref.watch(settingsStoreProvider).read<String>(_key),
  );

  /// 恢复默认值并清掉持久化键（一键还原用）。
  ///
  /// 与 [set] 的区别：这里**删除**磁盘上的键，而不是写入默认值——
  /// 配置文件里不出现这个键，等价于用户从未改过它。
  Future<void> resetToDefault() async {
    state = LyricAlignment.defaults;
    await ref.read(settingsStoreProvider).removeKeys(['lyricAlignment']);
  }

  Future<void> set(LyricAlignment alignment) async {
    if (alignment == state) return;
    state = alignment;
    await ref.read(settingsStoreProvider).patch({_key: alignment.name});
  }
}
