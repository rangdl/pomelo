import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_store.dart';

/// 歌词副标题的显示模式。
///
/// 三档对应「原词 / 翻译 / 音译」，以及翻译与音译同时显示。
enum LyricDisplayMode {
  /// 只显示主歌词。
  original('原词'),

  /// 主歌词 + 翻译。
  translation('翻译'),

  /// 主歌词 + 音译。
  romanization('音译'),

  /// 主歌词 + 翻译 + 音译。
  both('译+音');

  const LyricDisplayMode(this.label);

  /// 界面上显示的中文名。
  final String label;
}

/// 用户对副标题的**意图**。
///
/// 与「实际显示模式」分开：用户只说想要什么，能不能给由当前这首歌有没有
/// 翻译/音译决定。分离后，用户在有双语的歌上选了「译+音」，切到只有翻译的
/// 歌时不会失效——自动降级成「翻译」，界面也能标注哪个不可用。
///
/// 这比只存一个 [LyricDisplayMode] 枚举更宽容，对齐 EchoMusic 的
/// `wantTranslation` / `wantRomanization` + `hasTranslation` / `hasRomanization`。
class LyricDisplayIntent {
  const LyricDisplayIntent({
    this.wantTranslation = false,
    this.wantRomanization = false,
  });

  /// 用户是否想要翻译。
  final bool wantTranslation;

  /// 用户是否想要音译。
  final bool wantRomanization;

  /// 默认只显示原词。
  static const LyricDisplayIntent defaults = LyricDisplayIntent();

  LyricDisplayIntent copyWith({bool? wantTranslation, bool? wantRomanization}) {
    return LyricDisplayIntent(
      wantTranslation: wantTranslation ?? this.wantTranslation,
      wantRomanization: wantRomanization ?? this.wantRomanization,
    );
  }

  /// 落盘用的紧凑表示：两位分别代表翻译、音译。
  String encode() => '${wantTranslation ? 1 : 0}${wantRomanization ? 1 : 0}';

  /// 从落盘值恢复；格式不对时回退默认（只显示原词）。
  static LyricDisplayIntent decode(String? raw) {
    if (raw == null || raw.length != 2) return defaults;
    return LyricDisplayIntent(
      wantTranslation: raw[0] == '1',
      wantRomanization: raw[1] == '1',
    );
  }

  /// 按用户的意图在四档之间轮换：原词 → 翻译 → 音译 → 译+音 → 原词。
  ///
  /// 顺序与 EchoMusic 的 `cycleLyricsMode` 一致。用户在有翻译的歌上点一下就
  /// 能关掉机翻——这正是最常被需要的操作。
  LyricDisplayIntent next() {
    if (!wantTranslation && !wantRomanization) {
      return const LyricDisplayIntent(wantTranslation: true);
    }
    if (wantTranslation && !wantRomanization) {
      return const LyricDisplayIntent(wantRomanization: true);
    }
    if (!wantTranslation && wantRomanization) {
      return const LyricDisplayIntent(
        wantTranslation: true,
        wantRomanization: true,
      );
    }
    return defaults;
  }

  /// 结合当前曲目的数据可用性，得出**实际**显示模式。
  LyricDisplayMode resolve({
    required bool hasTranslation,
    required bool hasRomanization,
  }) {
    final t = wantTranslation && hasTranslation;
    final r = wantRomanization && hasRomanization;
    if (t && r) return LyricDisplayMode.both;
    if (t) return LyricDisplayMode.translation;
    if (r) return LyricDisplayMode.romanization;
    return LyricDisplayMode.original;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LyricDisplayIntent &&
          wantTranslation == other.wantTranslation &&
          wantRomanization == other.wantRomanization;

  @override
  int get hashCode => Object.hash(wantTranslation, wantRomanization);
}

const String lyricDisplayIntentKey = 'lyricDisplayIntent';

final lyricDisplayIntentProvider =
    NotifierProvider<LyricDisplayIntentNotifier, LyricDisplayIntent>(
      LyricDisplayIntentNotifier.new,
    );

class LyricDisplayIntentNotifier extends Notifier<LyricDisplayIntent> {
  @override
  LyricDisplayIntent build() => LyricDisplayIntent.decode(
    ref.watch(settingsStoreProvider).read<String>(lyricDisplayIntentKey),
  );

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = LyricDisplayIntent.defaults;
    await ref.read(settingsStoreProvider).removeKeys([lyricDisplayIntentKey]);
  }

  /// 切到下一档（原词 → 翻译 → 音译 → 译+音 → 原词）。
  Future<void> cycle() async {
    await set(state.next());
  }

  Future<void> set(LyricDisplayIntent intent) async {
    if (intent == state) return;
    state = intent;
    await ref.read(settingsStoreProvider).patch({
      lyricDisplayIntentKey: intent.encode(),
    });
  }
}
