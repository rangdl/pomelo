import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 歌词时间偏移：让歌词整体提前或延后出现。
///
/// 音源插件给出的 LRC 时间戳常常和实际音频对不上——有的整体快半秒，有的慢
/// 一两秒，还可能是 MV 版与录音室版混用。用户唯一的诉求是「手动拨一下」。
///
/// **符号约定**：`+` 表示歌词**延后**出现（听到这一句比看到晚），
/// `-` 表示歌词**提前**。这是用户最容易理解的表述——「歌词快了」就往下拨。
///
/// 实现上只影响 [LrcParser.activeIndex] 的查找位置，不改动解析出的时间戳：
/// 解析结果保持原样，偏移可随时归零而不需要重新解析。
abstract final class LyricOffset {
  /// 下限：-10 秒。
  static const int minMs = -10000;

  /// 上限：+10 秒。
  static const int maxMs = 10000;

  /// 滑杆步进：0.1 秒。人耳对歌词错位的感知阈值大约就是 0.1–0.2 秒。
  static const int stepMs = 100;

  /// 默认不偏移。
  static const int defaults = 0;

  /// 夹到合法范围。
  static int clamp(int ms) => ms.clamp(minMs, maxMs);

  /// 显示文案，如 `+0.5 秒` / `-1.2 秒` / `不偏移`。
  ///
  /// 用「秒」而不是「毫秒」：用户调的时候心里想的是「差半秒」，
  /// 不会去想 500ms。
  static String label(int ms) {
    if (ms == 0) return '不偏移';
    final seconds = (ms / 1000).toStringAsFixed(1);
    return ms > 0 ? '+$seconds 秒' : '$seconds 秒';
  }
}

final lyricOffsetProvider = NotifierProvider<LyricOffsetNotifier, int>(
  LyricOffsetNotifier.new,
);

class LyricOffsetNotifier extends Notifier<int> {
  static const String _key = 'lyricOffsetMs';

  /// 连续步进时的落盘防抖：长按一次可能产生几十档，不要每档都写盘。
  static const Duration _saveDebounce = Duration(milliseconds: 300);

  Timer? _saveTimer;

  @override
  int build() {
    ref.onDispose(() {
      _saveTimer?.cancel();
      _saveTimer = null;
    });
    return LyricOffset.clamp(
      ref.watch(settingsStoreProvider).read<int>(_key) ?? 0,
    );
  }

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    state = LyricOffset.defaults;
    await ref.read(settingsStoreProvider).removeKeys([_key]);
  }

  Future<void> set(int ms) async {
    final value = LyricOffset.clamp(ms);
    if (value == state) return;
    state = value;
    _saveTimer?.cancel();
    _saveTimer = Timer(_saveDebounce, () {
      _saveTimer = null;
      unawaited(ref.read(settingsStoreProvider).patch({_key: state}));
    });
  }
}
