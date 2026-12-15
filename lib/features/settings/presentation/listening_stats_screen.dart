import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/layout/window_class.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/listening_stats_range.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../library/domain/listening_stats.dart';
import '../../plugins/presentation/library_providers.dart';
import '../application/listening_stats_service.dart';

/// 听歌统计：最近 7 天柱状图 + 累计时长 + 最常听曲目。
class ListeningStatsScreen extends ConsumerStatefulWidget {
  const ListeningStatsScreen({super.key});

  @override
  ConsumerState<ListeningStatsScreen> createState() =>
      _ListeningStatsScreenState();
}

class _ListeningStatsScreenState extends ConsumerState<ListeningStatsScreen> {
  Future<void> _clear() async {
    final ok = await showAppConfirm(
      context: context,
      title: '清空听歌统计？',
      message: '将移除全部统计记录，此操作无法撤销。',
      confirmLabel: '清空',
      danger: true,
    );
    if (!ok || !mounted) return;
    final repo = await ref.read(trackLibraryRepositoryProvider.future);
    await repo.clearListeningStats();
    ref.invalidate(listeningStatsReportProvider);
    if (mounted) TopToast.success('已清空听歌统计');
  }

  @override
  Widget build(BuildContext context) {
    final days = ref.watch(listeningStatsRangeProvider);
    final async = ref.watch(listeningStatsReportProvider(days));
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('听歌统计'),
        actions: [TextButton(onPressed: _clear, child: const Text('清空'))],
      ),
      body: CenteredMaxWidth(
        child: async.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, _) => EmptyState(
            icon: Icons.error_outline_rounded,
            title: '加载失败',
            message: '$e',
            actions: [
              FilledButton.tonalIcon(
                onPressed: () =>
                    ref.invalidate(listeningStatsReportProvider(days)),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
            ],
          ),
          data: (report) => ListView(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              AppSpacing.sm,
              AppSpacing.page,
              pageBottomPadding(context, ref),
            ),
            children: [
              const SectionHeader('统计范围'),
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    child: Wrap(
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.sm,
                      children: [
                        for (final option in kStatsRangeDaysOptions)
                          ChoiceChip(
                            label: Text('最近 $option 天'),
                            selected: option == days,
                            onSelected: (_) => ref
                                .read(listeningStatsRangeProvider.notifier)
                                .set(option),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xl),
              const SectionHeader('概览'),
              GroupCard(
                children: [
                  SettingsItem(
                    icon: Icons.schedule_rounded,
                    title: '累计时长',
                    subtitle: _formatDuration(report.totalSeconds),
                    showChevron: false,
                  ),
                  SettingsItem(
                    icon: Icons.play_circle_outline_rounded,
                    title: '有效播放',
                    subtitle: '${report.totalPlays} 次',
                    showChevron: false,
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xl),
              SectionHeader('最近 $days 天'),
              GroupCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    child: _DailyChart(days: report.daily),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xl),
              const SectionHeader('最常听'),
              if (report.top.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.lg),
                  child: Text(
                    '还没有足够的播放记录',
                    style: TextStyle(
                      fontSize: AppText.rowSubtitle,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                GroupCard(
                  dividerIndent: AppSpacing.dividerIndentTrack,
                  children: [
                    for (final item in report.top)
                      SettingsItem(
                        icon: Icons.music_note_rounded,
                        title: _trackLabel(item.track),
                        subtitle:
                            '${item.total.plays} 次 · '
                            '${_formatDuration(item.total.playedMs ~/ 1000)}',
                        showChevron: false,
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  static String _trackLabel(Track track) {
    final artist = track.artist;
    return artist.isEmpty ? track.title : '${track.title} - $artist';
  }

  static String _formatDuration(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final s = seconds % 60;
    if (h > 0) return '$h 小时 $m 分';
    if (m > 0) return '$m 分 $s 秒';
    return '$s 秒';
  }
}

/// 7 天柱状图（纯 CustomPaint + 尺寸按最大值缩放）。
class _DailyChart extends StatelessWidget {
  const _DailyChart({required this.days});

  final List<DailyTotal> days;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final maxSeconds = days.fold<int>(
      0,
      (m, d) => d.seconds > m ? d.seconds : m,
    );
    return SizedBox(
      height: 140,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final d in days)
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Text(
                    d.seconds > 0 ? '${(d.seconds / 60).round()}m' : '',
                    style: TextStyle(
                      fontSize: AppText.compact,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Container(
                    height: maxSeconds <= 0
                        ? 2
                        : (100 * d.seconds / maxSeconds).clamp(2, 100),
                    margin: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primary,
                      borderRadius: AppRadius.badgeBorder,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    d.day.substring(5),
                    style: TextStyle(
                      fontSize: AppText.compact,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
