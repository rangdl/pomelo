import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/lyric_display_intent.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import 'lyric_picker_dialog.dart';
import 'playback_providers.dart';

/// 歌词显示模式按钮：点击在「原词 → 翻译 → 音译 → 译+音」之间轮换。
///
/// 点击直接轮换而不是弹菜单，是因为最高频的操作是「关掉机翻」——一次点击
/// 就够。想精确选某一档时，长按弹出选择表。
///
/// 当前曲目没有翻译/音译时不显示按钮：给了也没用，反而占位置。
class LyricDisplayModeButton extends ConsumerWidget {
  const LyricDisplayModeButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final availability = ref.watch(lyricSecondaryAvailabilityProvider);
    // 两个副标题都没有，这个按钮没有任何可切的东西。
    if (!availability.hasTranslation && !availability.hasRomanization) {
      return const SizedBox.shrink();
    }

    final intent = ref.watch(lyricDisplayIntentProvider);
    final mode = intent.resolve(
      hasTranslation: availability.hasTranslation,
      hasRomanization: availability.hasRomanization,
    );

    return Tooltip(
      message: '歌词显示：${mode.label}',
      child: InkWell(
        mouseCursor: AppInteraction.clickCursor,
        borderRadius: BorderRadius.circular(AppRadius.floating),
        onTap: () => ref.read(lyricDisplayIntentProvider.notifier).cycle(),
        onLongPress: () => _pickMode(context, ref, availability),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _iconOf(mode),
                size: 18,
                color: mode == LyricDisplayMode.original
                    ? AppOverlay.onMediaLow
                    : AppOverlay.onMediaHigh,
              ),
              const SizedBox(width: 4),
              Text(
                mode.label,
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: mode == LyricDisplayMode.original
                      ? AppOverlay.onMediaLow
                      : AppOverlay.onMediaHigh,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static IconData _iconOf(LyricDisplayMode mode) => switch (mode) {
    LyricDisplayMode.original => Icons.subject_rounded,
    LyricDisplayMode.translation => Icons.translate_rounded,
    LyricDisplayMode.romanization => Icons.abc_rounded,
    LyricDisplayMode.both => Icons.list_alt_rounded,
  };

  /// 长按精确选择。不可用的档位显示为禁用并说明原因。
  Future<void> _pickMode(
    BuildContext context,
    WidgetRef ref,
    ({bool hasTranslation, bool hasRomanization}) availability,
  ) async {
    final intent = ref.read(lyricDisplayIntentProvider);
    final picked = await showSelectionSheet<LyricDisplayIntent>(
      context: context,
      title: '歌词显示',
      options: [
        SelectionOption(value: const LyricDisplayIntent(), label: '原词'),
        // 不可用的档位仍然可选，但把「本曲无」写进标签：用户切过去会看到
        // 原词，而不是莫名其妙什么都没变。
        SelectionOption(
          value: const LyricDisplayIntent(wantTranslation: true),
          label: availability.hasTranslation ? '翻译' : '翻译（本曲无）',
        ),
        SelectionOption(
          value: const LyricDisplayIntent(wantRomanization: true),
          label: availability.hasRomanization ? '音译' : '音译（本曲无）',
        ),
        const SelectionOption(
          value: LyricDisplayIntent(
            wantTranslation: true,
            wantRomanization: true,
          ),
          label: '翻译 + 音译',
        ),
      ],
      current: intent,
    );
    if (picked == null) return;
    await ref.read(lyricDisplayIntentProvider.notifier).set(picked);
  }
}

/// 歌词版本按钮：打开「选择歌词」弹窗，手动搜索 / 切换版本。
///
/// 与旧的「来源切换」合并成一个入口：用户要的结果都是「换一份歌词」，
/// 分成两个按钮反而要记「该点哪个」。弹窗里既能换插件、又能搜索版本。
///
/// 只有插件支持歌词搜索时才显示；没有任何来源可选时也不显示。
class LyricSourceButton extends ConsumerWidget {
  const LyricSourceButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sources = ref.watch(lyricSourcesProvider).value ?? const [];
    final track = ref.watch(nowPlayingProvider);
    if (track == null) return const SizedBox.shrink();
    // 一个来源都没有时也允许打开：弹窗里可能还能按歌名搜到别的版本。
    // 真正搜不到时弹窗自己显示空状态，不需要在这里预判。

    final picked = ref.watch(pickedLyricCandidateProvider);
    final selectedSource = ref.watch(preferredLyricSourceProvider);
    final label = picked != null
        ? '手动'
        : selectedSource == null
        ? '自动'
        : sources
                  .where((s) => s.id == selectedSource)
                  .map((s) => s.label)
                  .firstOrNull ??
              '自动';
    final highlighted = picked != null || selectedSource != null;

    return Tooltip(
      message: '选择歌词（当前：$label）',
      child: InkWell(
        mouseCursor: AppInteraction.clickCursor,
        borderRadius: BorderRadius.circular(AppRadius.floating),
        onTap: () => showLyricPicker(context, track: track),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.source_rounded,
                size: 18,
                color: highlighted
                    ? AppOverlay.onMediaHigh
                    : AppOverlay.onMediaLow,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: AppText.compact,
                  color: highlighted
                      ? AppOverlay.onMediaHigh
                      : AppOverlay.onMediaLow,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
