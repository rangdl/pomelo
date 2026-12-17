import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/lock_screen_lyric.dart';
import '../../../shared/settings/loudness_normalization.dart';
import '../../../shared/settings/lyric_alignment.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/settings/tls_policy.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/equalizer_controller.dart';
import '../../playback/presentation/playback_providers.dart';

/// 播放设置：音质、音量、速度、睡眠定时器、播放行为。
class PlaybackSettingsScreen extends ConsumerStatefulWidget {
  const PlaybackSettingsScreen({super.key});

  @override
  ConsumerState<PlaybackSettingsScreen> createState() =>
      _PlaybackSettingsScreenState();
}

class _PlaybackSettingsScreenState
    extends ConsumerState<PlaybackSettingsScreen> {
  /// 当前音量/速度（本地镜像，改完立刻反映到副标题）。
  double _volume = 100;
  double _speed = 1.0;

  @override
  void initState() {
    super.initState();
    final player = ref.read(audioPlayerProvider);
    _volume = player.volume;
    _speed = player.speed;
  }

  @override
  Widget build(BuildContext context) {
    final quality = ref.watch(audioQualityProvider);
    final sleepAt = ref.watch(sleepTimerProvider);
    final openPlayerOnPlay = ref.watch(openPlayerOnPlayProvider);
    final loudnessOn = ref.watch(loudnessNormalizationProvider);
    final lockLyricMode = ref.watch(lockScreenLyricModeProvider);
    final lyricAlign = ref.watch(lyricAlignmentProvider);
    final lyricOffset = ref.watch(lyricOffsetProvider);
    final failureLimit = ref.watch(consecutiveFailureLimitProvider);
    final tlsPolicy = ref.watch(tlsPolicyProvider);
    final equalizer = ref.watch(equalizerControllerProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('播放设置')),
      body: ContentFrame(
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.page,
            AppSpacing.sm,
            AppSpacing.page,
            pageBottomPadding(context, ref),
          ),
          children: [
            const SectionHeader('播放'),
            GroupCard(
              children: [
                // 4 档 → 移动端底部 sheet / 桌面端下拉。
                SettingsSelect<AudioQuality>(
                  icon: Icons.graphic_eq_rounded,
                  title: '默认音质',
                  current: quality,
                  options: [
                    for (final q in AudioQuality.values)
                      SelectionOption(value: q, label: q.label),
                  ],
                  onChanged: (v) =>
                      ref.read(audioQualityProvider.notifier).set(v),
                ),
                SettingsItem(
                  icon: Icons.volume_up_rounded,
                  title: '音量',
                  subtitle: '${_volume.round()}%',
                  onTap: _pickVolume,
                ),
                SettingsItem(
                  icon: Icons.speed_rounded,
                  title: '播放速度',
                  subtitle: '${_speed.toStringAsFixed(2)}x',
                  onTap: _pickSpeed,
                ),
                SettingsItem(
                  icon: Icons.graphic_eq_rounded,
                  title: '均衡器',
                  subtitle: _equalizerLabel(equalizer),
                  onTap: () => context.push('/settings/playback/equalizer'),
                ),
                // 剩余时间每秒走字：用独立的 ValueNotifier，不走 provider
                // 重建——每秒 notifyListeners 会让整页重建。
                ValueListenableBuilder<Duration>(
                  valueListenable: ref
                      .read(sleepTimerProvider.notifier)
                      .remaining,
                  builder: (context, remaining, _) {
                    final waiting = ref
                        .read(sleepTimerProvider.notifier)
                        .waitingForTrackEnd;
                    return SettingsItem(
                      icon: Icons.bedtime_rounded,
                      title: '睡眠定时器',
                      subtitle: _sleepLabel(sleepAt, remaining, waiting),
                      onTap: _pickSleep,
                    );
                  },
                ),
                SettingsItem(
                  icon: Icons.open_in_full_rounded,
                  title: '点击歌曲进入播放页',
                  subtitle: openPlayerOnPlay ? '开启' : '关闭',
                  showChevron: false,
                  trailing: Switch(
                    value: openPlayerOnPlay,
                    onChanged: (v) =>
                        ref.read(openPlayerOnPlayProvider.notifier).set(v),
                  ),
                  onTap: () => ref
                      .read(openPlayerOnPlayProvider.notifier)
                      .set(!openPlayerOnPlay),
                ),
                SettingsItem(
                  icon: Icons.graphic_eq_rounded,
                  title: LoudnessNormalization.title,
                  subtitle: LoudnessNormalization.subtitle,
                  showChevron: false,
                  trailing: Switch(
                    value: loudnessOn,
                    onChanged: (v) => _setLoudness(ref, v),
                  ),
                  onTap: () => _setLoudness(ref, !loudnessOn),
                ),
                // 11 档 → 移动端底部 sheet / 桌面端下拉。
                SettingsSelect<int>(
                  icon: Icons.skip_next_rounded,
                  title: '连续失败停止',
                  current: failureLimit.value,
                  description: '只在顺序播放自动切歌时计数，手动点播不受影响。',
                  options: [
                    for (var i = 0; i <= 10; i++)
                      SelectionOption(
                        value: i,
                        label: i == 0 ? '失败即暂停' : '连续 $i 首后停止',
                      ),
                  ],
                  onChanged: (v) =>
                      ref.read(consecutiveFailureLimitProvider.notifier).set(v),
                ),
                // 播放页歌词的对齐方式；3 个选项 → 点击轮询。
                CycleSettingItem<LyricAlignment>(
                  icon: Icons.format_align_center_rounded,
                  title: '歌词对齐方式',
                  values: LyricAlignment.values,
                  current: lyricAlign,
                  labelOf: (v) => v.label,
                  onChanged: (v) =>
                      ref.read(lyricAlignmentProvider.notifier).set(v),
                ),
                // 201 档 → 滑杆弹层，不能做成选项列表。
                SettingsItem(
                  icon: Icons.av_timer_rounded,
                  title: '歌词时间偏移',
                  subtitle: LyricOffset.label(lyricOffset),
                  onTap: _pickLyricOffset,
                ),
                // 仅 iOS：控制中心 / 锁屏媒体卡是否显示歌词及所在位置。
                // 3 个选项 → 点击轮询，不再弹层。
                if (ref.watch(platformCapabilitiesProvider).isIOS)
                  CycleSettingItem<LockScreenLyricMode>(
                    icon: Icons.lyrics_rounded,
                    title: '控制中心显示歌词',
                    values: LockScreenLyricMode.values,
                    current: lockLyricMode,
                    labelOf: (v) => v.label,
                    onChanged: (v) =>
                        ref.read(lockScreenLyricModeProvider.notifier).set(v),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            const SectionHeader('网络'),
            GroupCard(
              children: [
                // 2 个选项 → 点击轮询。
                CycleSettingItem<TlsPolicy>(
                  icon: Icons.verified_user_outlined,
                  title: '证书校验',
                  values: TlsPolicy.values,
                  current: tlsPolicy,
                  labelOf: (v) => v.label,
                  subtitleOf: (v) => v.description,
                  onChanged: (v) => ref.read(tlsPolicyProvider.notifier).set(v),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 均衡器副标题：未开启 / 预设名 / 自定义 / 不支持。
  String _equalizerLabel(EqualizerUiState state) {
    if (state.probed && !state.supported) return '当前设备不支持';
    if (!state.enabled) return '关闭';
    if (state.preset != null) return state.preset!.label;
    return '自定义';
  }

  Future<void> _pickVolume() async {
    final player = ref.read(audioPlayerProvider);
    var value = _volume;
    await showAppModal<void>(
      context: context,
      title: '音量',
      body: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => Row(
          children: [
            const Icon(Icons.volume_down_rounded),
            Expanded(
              child: Slider(
                value: value,
                max: 100,
                onChanged: (v) {
                  setLocal(() => value = v);
                  player.setVolume(v);
                },
              ),
            ),
            SizedBox(
              width: 42,
              child: Text('${value.round()}%', textAlign: TextAlign.end),
            ),
          ],
        ),
      ),
      actions: (ctx) => [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('完成'),
        ),
      ],
    );
    if (!mounted) return;
    setState(() => _volume = player.volume);
    await ref.read(settingsStoreProvider).patch({'volume': player.volume});
  }

  /// 歌词时间偏移：±10 秒、0.1 秒步进，用滑杆而非选项列表（共 201 档）。
  ///
  /// 与音量一样在弹层里实时生效：用户在播放页就能听到/看到歌词跟着动，
  /// 关掉弹层即完成。不在这里做「预览」，因为歌词本来就在播放页上跑着。
  Future<void> _pickLyricOffset() async {
    await showAppModal<void>(
      context: context,
      title: '歌词时间偏移',
      body: (ctx) => Consumer(
        builder: (ctx, innerRef, _) {
          final value = innerRef.watch(lyricOffsetProvider);
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                LyricOffset.label(value),
                style: Theme.of(ctx).textTheme.headlineSmall,
              ),
              const SizedBox(height: AppSpacing.sm),
              Slider(
                value: value.toDouble(),
                min: LyricOffset.minMs.toDouble(),
                max: LyricOffset.maxMs.toDouble(),
                divisions:
                    (LyricOffset.maxMs - LyricOffset.minMs) ~/
                    LyricOffset.stepMs,
                label: LyricOffset.label(value),
                onChanged: (v) {
                  // 滑杆是连续值，量化到 0.1 秒再落库，避免存下 137ms
                  // 这种用户根本没有意图的值。
                  final ms =
                      (v / LyricOffset.stepMs).round() * LyricOffset.stepMs;
                  innerRef.read(lyricOffsetProvider.notifier).set(ms);
                },
              ),
              Text(
                '正值让歌词延后出现，负值让它提前。',
                style: TextStyle(
                  fontSize: AppText.rowSubtitle,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          );
        },
      ),
      actions: (ctx) => [
        TextButton(
          // 走 provider 而非局部变量：弹层 body 是 Consumer，改完立即重建，
          // 滑杆和文案一起回到中间。
          onPressed: () =>
              ref.read(lyricOffsetProvider.notifier).set(LyricOffset.defaults),
          child: const Text('归零'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('完成'),
        ),
      ],
    );
  }

  Future<void> _pickSpeed() async {
    final player = ref.read(audioPlayerProvider);
    const options = [0.75, 1.0, 1.25, 1.5, 2.0];
    final picked = await showSelectionSheet<double>(
      context: context,
      title: '播放速度',
      current: _speed,
      options: [
        for (final v in options)
          SelectionOption(value: v, label: '${v.toStringAsFixed(2)}x'),
      ],
    );
    if (picked == null || !mounted) return;
    await player.setSpeed(picked);
    setState(() => _speed = picked);
    await ref.read(settingsStoreProvider).patch({'speed': picked});
  }

  /// 切换响度归一，并立即把新的 af 链下发到播放器。
  ///
  /// 落盘与下发是两件事：只改设置不下发的话，用户要等下一次切歌才听到效果，
  /// 会以为开关没生效。
  Future<void> _setLoudness(WidgetRef ref, bool value) async {
    await ref.read(loudnessNormalizationProvider.notifier).set(value);
    await ref.read(equalizerControllerProvider.notifier).onLoudnessChanged();
  }

  Future<void> _pickSleep() async {
    final notifier = ref.read(sleepTimerProvider.notifier);
    final active =
        ref.read(sleepTimerProvider) != null || notifier.waitingForTrackEnd;
    final picked = await showSelectionSheet<_SleepChoice>(
      context: context,
      title: '睡眠定时器',
      current: null,
      options: [
        for (final m in const [15, 30, 45, 60, 90])
          SelectionOption(
            value: _SleepChoice(m, SleepTimerMode.countdown),
            label: '$m 分钟后暂停',
          ),
        for (final m in const [15, 30, 45, 60, 90])
          SelectionOption(
            value: _SleepChoice(m, SleepTimerMode.endOfTrack),
            label: '$m 分钟后，播完当前曲暂停',
          ),
        if (active)
          const SelectionOption(value: _SleepChoice(0, null), label: '关闭定时器'),
      ],
    );
    if (picked == null) return;
    if (picked.minutes == 0) {
      notifier.cancel();
      return;
    }
    notifier.start(
      Duration(minutes: picked.minutes),
      mode: picked.mode ?? SleepTimerMode.countdown,
    );
  }

  /// 睡眠定时的选择项：分钟数 + 模式（0 分钟表示关闭）。
  ///
  /// 用一个组合值而不是两个独立参数：`showSelectionSheet` 的选项是单一
  /// 值列表，把「15 分钟倒计时」与「15 分钟播完暂停」做成两个选项最直观。
  static String _sleepLabel(DateTime? at, Duration remaining, bool waiting) {
    if (waiting) return '当前曲播完后暂停';
    if (at == null) return '未开启';
    if (remaining <= Duration.zero) return '未开启';
    final minutes = (remaining.inSeconds / 60).ceil();
    final seconds = remaining.inSeconds % 60;
    // 不足 1 分钟时显示秒，否则显示「约 N 分钟」——用户设 15 分钟时不需要
    // 看秒数跳动，但最后 1 分钟需要知道还剩多久。
    if (minutes <= 1) return '约 $seconds 秒后暂停';
    return '约 $minutes 分钟后暂停';
  }
}

/// 睡眠定时器的一项选择：分钟数 + 模式。
///
/// [showSelectionSheet] 的选项是单一值列表，而这里需要同时表达「多久」与
/// 「怎么停」。把小组合成一条值，比让用户点两次（先选时长再选模式）少一步。
/// `minutes == 0` 表示关闭定时器，[mode] 忽略。
class _SleepChoice {
  const _SleepChoice(this.minutes, this.mode);

  final int minutes;
  final SleepTimerMode? mode;

  @override
  bool operator ==(Object other) =>
      other is _SleepChoice && other.minutes == minutes && other.mode == mode;

  @override
  int get hashCode => Object.hash(minutes, mode);
}
