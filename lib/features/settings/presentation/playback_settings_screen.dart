import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/responsive/app_responsive.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/lock_screen_lyric.dart';
import '../../../shared/settings/loudness_normalization.dart';
import '../../../shared/settings/lyric_alignment.dart';
import '../../../shared/settings/lyric_color.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../../../shared/settings/open_player_on_play.dart';
import '../../../shared/settings/playback_resilience.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../../shared/settings/tls_policy.dart';
import '../../../shared/settings/settings_store.dart';
import '../../../shared/models/track.dart';
import '../../../shared/ui/page_bottom_inset.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/top_toast.dart';
import '../../../shared/widgets/widgets.dart';
import '../../playback/application/equalizer_controller.dart';
import '../../playback/data/audio_player_service.dart';
import '../../playback/presentation/lyric_offset_actions.dart';
import '../../playback/presentation/playback_providers.dart';

/// 播放设置：音质、音量、速度、睡眠定时器、播放行为。
///
/// 数值类设置（音量 / 播放速度 / 歌词偏移 / 连续失败停止）统一用行内步进器
/// [StepperSettingItem]，不再点开弹层拖滑杆或选档位。
class PlaybackSettingsScreen extends ConsumerStatefulWidget {
  const PlaybackSettingsScreen({super.key});

  @override
  ConsumerState<PlaybackSettingsScreen> createState() =>
      _PlaybackSettingsScreenState();
}

class _PlaybackSettingsScreenState
    extends ConsumerState<PlaybackSettingsScreen> {
  /// 音量 / 播放速度落盘的防抖：长按连续调整时不要每一档都写一次磁盘。
  static const Duration _saveDebounce = Duration(milliseconds: 300);

  late final SettingsStore _store;
  final Map<String, dynamic> _pendingSave = {};
  Timer? _saveTimer;

  @override
  void initState() {
    super.initState();
    _store = ref.read(settingsStoreProvider);
    // 响度归一的滤镜可用性需要探测后才能决定开关是否可点：
    // 只探 dynaudnorm，不动均衡器（均衡器页自己会探）。
    //
    // 探测要取播放器后端：某些只渲染本页 UI 的场景（如单测）没有真实
    // 播放器，拿不到后端时忽略即可，开关保持可用。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(
        ref
            .read(equalizerControllerProvider.notifier)
            .ensureLoudnessProbed()
            .catchError((Object _) {}),
      );
    });
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    if (_pendingSave.isNotEmpty) {
      // 离开页面时把还没落盘的最后一档写掉，避免用户调完立刻返回丢设置。
      unawaited(_store.patch(Map<String, dynamic>.from(_pendingSave)));
      _pendingSave.clear();
    }
    super.dispose();
  }

  void _scheduleSave(String key, Object value) {
    _pendingSave[key] = value;
    _saveTimer?.cancel();
    _saveTimer = Timer(_saveDebounce, _flushSave);
  }

  void _flushSave() {
    if (_pendingSave.isEmpty) return;
    final values = Map<String, dynamic>.from(_pendingSave);
    _pendingSave.clear();
    unawaited(_store.patch(values));
  }

  @override
  Widget build(BuildContext context) {
    final player = ref.read(audioPlayerProvider);
    final quality = ref.watch(audioQualityProvider);
    final sleepAt = ref.watch(sleepTimerProvider);
    final openPlayerOnPlay = ref.watch(openPlayerOnPlayProvider);
    final loudnessOn = ref.watch(loudnessNormalizationProvider);
    final lockLyricMode = ref.watch(lockScreenLyricModeProvider);
    final lyricAlign = ref.watch(lyricAlignmentProvider);
    final lyricColor = ref.watch(lyricColorModeProvider);
    final lyricOffset = ref.watch(lyricOffsetProvider);
    final nowPlaying = ref.watch(nowPlayingProvider);
    final trackOffset = ref.watch(currentTrackLyricOffsetProvider);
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
                // 音量读播放器实时流：通知栏/系统音量键改过之后这里也会同步。
                StreamBuilder<double>(
                  stream: player.volumeStream,
                  initialData: player.volume,
                  builder: (context, snap) {
                    final volume = (snap.data ?? player.volume)
                        .clamp(0.0, 100.0)
                        .toDouble();
                    return StepperSettingItem(
                      icon: Icons.volume_up_rounded,
                      title: '音量',
                      value: volume,
                      min: 0,
                      max: 100,
                      step: 5,
                      labelOf: (v) => '${v.round()}%',
                      onChanged: (v) {
                        unawaited(player.setVolume(v));
                        _scheduleSave('volume', v);
                      },
                    );
                  },
                ),
                // 速度步进 0.05；范围与桌面倍速面板/引擎对齐（0.1–5.0），
                // 避免 3.0x 等档位在设置页被夹成 2.00x 导致显示与实际不一致。
                StreamBuilder<double>(
                  stream: player.speedStream,
                  initialData: player.speed,
                  builder: (context, snap) {
                    final speed = (snap.data ?? player.speed)
                        .clamp(
                          AudioPlayerService.minSpeed,
                          AudioPlayerService.maxSpeed,
                        )
                        .toDouble();
                    return StepperSettingItem(
                      icon: Icons.speed_rounded,
                      title: '播放速度',
                      value: speed,
                      min: AudioPlayerService.minSpeed,
                      max: AudioPlayerService.maxSpeed,
                      step: 0.05,
                      labelOf: (v) => '${v.toStringAsFixed(2)}x',
                      onChanged: (v) {
                        unawaited(player.setSpeed(v));
                        _scheduleSave('speed', v);
                      },
                    );
                  },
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
                  subtitle: _loudnessSubtitle(equalizer),
                  showChevron: false,
                  trailing: Switch(
                    value: loudnessOn,
                    onChanged: loudnessDisabled(equalizer)
                        ? null
                        : (v) => _setLoudness(ref, v),
                  ),
                  onTap: loudnessDisabled(equalizer)
                      ? null
                      : () => _setLoudness(ref, !loudnessOn),
                ),
                // 0–10 档 → 行内步进器（0 = 失败即暂停）。
                StepperSettingItem(
                  icon: Icons.skip_next_rounded,
                  title: '连续失败停止',
                  subtitle: '顺序播放自动切歌时计数',
                  value: failureLimit.value.toDouble(),
                  min: 0,
                  max: 10,
                  step: 1,
                  labelOf: (v) => v.round() == 0 ? '失败即暂停' : '${v.round()} 首',
                  onChanged: (v) => ref
                      .read(consecutiveFailureLimitProvider.notifier)
                      .set(v.round()),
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
                // 歌词颜色：默认跟随主题色，6 个选项 → 点击轮询。
                CycleSettingItem<LyricColorMode>(
                  icon: Icons.palette_rounded,
                  title: '歌词颜色',
                  values: LyricColorMode.values,
                  current: lyricColor,
                  labelOf: (v) => v.label,
                  onChanged: (v) =>
                      ref.read(lyricColorModeProvider.notifier).set(v),
                ),
                // ±10 秒、0.1 秒步进 → 行内步进器（长按可连续调整）。
                StepperSettingItem(
                  icon: Icons.av_timer_rounded,
                  title: '歌词时间偏移',
                  subtitle: nowPlaying == null
                      ? '全局偏移；在播曲目叠加「仅本曲」偏移'
                      : '全局偏移 · 当前实际生效 '
                            '${LyricOffset.label(lyricOffset + trackOffset)}',
                  value: lyricOffset.toDouble(),
                  min: LyricOffset.minMs.toDouble(),
                  max: LyricOffset.maxMs.toDouble(),
                  step: LyricOffset.stepMs.toDouble(),
                  labelOf: (v) => LyricOffset.label(v.round()),
                  onChanged: (v) =>
                      ref.read(lyricOffsetProvider.notifier).set(v.round()),
                ),
                // 按曲偏移：只作用于当前曲目，保存到 DB 的 lyrics.offset_ms，
                // 播放时与上面的全局偏移叠加生效。
                _TrackLyricOffsetRow(
                  key: ValueKey(
                    'track-lyric-offset-${nowPlaying?.id ?? ''}-'
                    '${nowPlaying?.identity ?? ''}-${nowPlaying?.title ?? ''}',
                  ),
                  item: nowPlaying,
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

  /// 响度归一开关是否禁用：探测完成且内核缺 dynaudnorm 时。
  bool loudnessDisabled(EqualizerUiState state) =>
      state.loudnessProbed && !state.loudnessSupported;

  /// 响度归一副标题：不可用时把原因写清楚，而不是只置灰。
  String _loudnessSubtitle(EqualizerUiState state) {
    if (!loudnessDisabled(state)) return LoudnessNormalization.subtitle;
    final reason = state.loudnessProbeReason;
    return reason == null || reason.isEmpty
        ? '当前设备不支持响度归一'
        : '当前设备不支持响度归一（$reason）';
  }

  /// 切换响度归一，并立即把新的 af 链下发到播放器。
  ///
  /// 落盘与下发是两件事：只改设置不下发的话，用户要等下一次切歌才听到效果，
  /// 会以为开关没生效。
  Future<void> _setLoudness(WidgetRef ref, bool value) async {
    final ctrl = ref.read(equalizerControllerProvider.notifier);
    if (value) {
      // 打开前先确保探测过：内核缺滤镜时直接拒绝并提示，
      // 不让用户看到一个「开着但没用」的开关。
      try {
        await ctrl.ensureLoudnessProbed();
      } catch (_) {
        // 拿不到播放器后端时不做判断，保持开关可点。
      }
      final state = ref.read(equalizerControllerProvider);
      if (state.loudnessProbed && !state.loudnessSupported) {
        TopToast.warning('当前设备不支持响度归一');
        return;
      }
    }
    await ref.read(loudnessNormalizationProvider.notifier).set(value);
    await ctrl.onLoudnessChanged();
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

/// 「仅本曲」歌词偏移行：只在当前正在播放的曲目上生效。
///
/// 写入 DB `lyrics.offset_ms`，连续点按按 300ms 防抖合并，离开页面时把
/// 最后一档写掉，避免调完立刻返回丢失。
class _TrackLyricOffsetRow extends ConsumerStatefulWidget {
  const _TrackLyricOffsetRow({super.key, required this.item});

  final Track? item;

  @override
  ConsumerState<_TrackLyricOffsetRow> createState() =>
      _TrackLyricOffsetRowState();
}

class _TrackLyricOffsetRowState extends ConsumerState<_TrackLyricOffsetRow> {
  static const Duration _saveDebounce = Duration(milliseconds: 300);

  late final TrackLyricOffsetActions _actions;
  double? _local;
  Timer? _timer;
  Track? _pendingItem;
  int? _pendingValue;
  int _writeSerial = 0;

  @override
  void initState() {
    super.initState();
    _actions = ref.read(trackLyricOffsetActionsProvider);
  }

  @override
  void dispose() {
    _timer?.cancel();
    final item = _pendingItem;
    final value = _pendingValue;
    if (item != null && value != null) {
      unawaited(_actions.set(item, value).catchError((Object _) {}));
    }
    super.dispose();
  }

  void _onChanged(Track item, double value) {
    setState(() => _local = value);
    _pendingItem = item;
    _pendingValue = value.round();
    _timer?.cancel();
    _timer = Timer(_saveDebounce, _flush);
  }

  void _flush() {
    _timer?.cancel();
    _timer = null;
    final item = _pendingItem;
    final value = _pendingValue;
    _pendingItem = null;
    _pendingValue = null;
    if (item == null || value == null) return;
    final serial = ++_writeSerial;
    unawaited(
      _actions.set(item, value).catchError((Object error) {
        if (!mounted || serial != _writeSerial) return;
        setState(() => _local = null);
        TopToast.error('保存本曲偏移失败：$error');
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final trackId = item?.id;
    if (trackId != null) {
      ref.listen(trackLyricOffsetProvider(trackId), (_, next) {
        final persisted = next.value;
        if (!mounted || persisted == null) return;
        if (_local != null && _local!.round() == persisted) {
          setState(() => _local = null);
        }
      });
    }
    final persisted = trackId == null
        ? 0
        : (ref.watch(trackLyricOffsetProvider(trackId)).value ?? 0);
    final current = _local ?? persisted.toDouble();
    final title = item?.title.trim() ?? '';
    return StepperSettingItem(
      icon: Icons.music_note_rounded,
      title: '仅本曲',
      subtitle: item == null
          ? '当前没有播放中的曲目'
          : '仅对「${title.isEmpty ? '未知曲目' : title}」生效，与全局偏移叠加',
      value: current,
      min: LyricOffset.minMs.toDouble(),
      max: LyricOffset.maxMs.toDouble(),
      step: LyricOffset.stepMs.toDouble(),
      enabled: item != null,
      labelOf: (v) => LyricOffset.label(v.round()),
      onChanged: (v) {
        final playing = item;
        if (playing == null) return;
        _onChanged(playing, v);
      },
    );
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
