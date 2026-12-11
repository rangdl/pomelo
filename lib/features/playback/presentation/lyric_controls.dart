import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/lyric_display_intent.dart';
import '../../../shared/widgets/widgets.dart';
import '../../plugins/application/plugin_content_service.dart';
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
        borderRadius: BorderRadius.circular(18),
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
                    ? Colors.white54
                    : Colors.white,
              ),
              const SizedBox(width: 4),
              Text(
                mode.label,
                style: TextStyle(
                  fontSize: 12,
                  color: mode == LyricDisplayMode.original
                      ? Colors.white54
                      : Colors.white,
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

/// 歌词来源按钮：列出当前曲目的所有可用来源，手动切换。
///
/// 只在有**多个**来源时显示——只有一个来源时切换没有意义。
class LyricSourceButton extends ConsumerWidget {
  const LyricSourceButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sources = ref.watch(lyricSourcesProvider).value ?? const [];
    if (sources.length < 2) return const SizedBox.shrink();

    final selected = ref.watch(preferredLyricSourceProvider);
    final label = selected == null
        ? '自动'
        : sources
                  .where((s) => s.id == selected)
                  .map((s) => s.label)
                  .firstOrNull ??
              '自动';

    return Tooltip(
      message: '歌词来源：$label',
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => _pickSource(context, ref, sources),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.source_rounded,
                size: 18,
                color: selected == null ? Colors.white54 : Colors.white,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  color: selected == null ? Colors.white54 : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickSource(
    BuildContext context,
    WidgetRef ref,
    List<LyricCandidate> sources,
  ) async {
    // 用哨兵字符串而不是 null：`showSelectionSheet` 的返回值把「选中 null」
    // 和「取消」混在一起，区分不开「选自动」与「关掉弹层没选」。
    const autoValue = '__auto__';
    final current = ref.read(preferredLyricSourceProvider) ?? autoValue;
    final picked = await showSelectionSheet<String>(
      context: context,
      title: '歌词来源',
      options: [
        // 自动：按默认优先级挑第一个有歌词的来源。
        const SelectionOption(value: autoValue, label: '自动'),
        for (final s in sources) SelectionOption(value: s.id, label: s.label),
      ],
      current: current,
    );
    if (picked == null) return; // 用户取消了，保持原选择
    ref
        .read(preferredLyricSourceProvider.notifier)
        .select(picked == autoValue ? null : picked);
  }
}
