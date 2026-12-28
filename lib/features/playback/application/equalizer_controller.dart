import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/equalizer.dart';
import '../../../shared/settings/loudness_normalization.dart';
import '../data/equalizer_backend.dart';
import '../../../shared/models/equalizer.dart';
import '../presentation/playback_providers.dart';

/// 均衡器对外的完整状态。
class EqualizerUiState {
  const EqualizerUiState({
    required this.enabled,
    required this.gains,
    required this.preset,
    this.support = EqualizerSupport.unknown,
    this.probeReason,
    this.loudnessSupport = EqualizerSupport.unknown,
    this.loudnessProbeReason,
    this.applyFailed = false,
  });

  final bool enabled;
  final List<double> gains;

  /// 当前匹配的预设；null 表示自定义。
  final EqualizerPreset? preset;

  final EqualizerSupport support;

  /// 探测失败原因（[support] 为 unsupported 时有值）。
  final String? probeReason;

  /// 响度归一（`dynaudnorm`）的探测结果，与均衡器分开探测。
  final EqualizerSupport loudnessSupport;

  /// 响度归一探测失败原因（[loudnessSupport] 为 unsupported 时有值）。
  final String? loudnessProbeReason;

  /// 最近一次下发是否失败（用于界面提示「设置未生效」）。
  final bool applyFailed;

  bool get supported => support == EqualizerSupport.supported;
  bool get probed => support != EqualizerSupport.unknown;

  /// 响度归一滤镜是否可用。
  bool get loudnessSupported => loudnessSupport == EqualizerSupport.supported;
  bool get loudnessProbed => loudnessSupport != EqualizerSupport.unknown;

  /// 整条链是否真的在生效（开关打开 + 内核支持 + 有过非平坦增益）。
  bool get active => enabled && supported;

  EqualizerUiState copyWith({
    bool? enabled,
    List<double>? gains,
    EqualizerPreset? preset,
    bool clearPreset = false,
    EqualizerSupport? support,
    String? probeReason,
    bool clearProbeReason = false,
    EqualizerSupport? loudnessSupport,
    String? loudnessProbeReason,
    bool clearLoudnessProbeReason = false,
    bool? applyFailed,
  }) {
    return EqualizerUiState(
      enabled: enabled ?? this.enabled,
      gains: gains ?? this.gains,
      preset: clearPreset ? null : (preset ?? this.preset),
      support: support ?? this.support,
      probeReason: clearProbeReason ? null : (probeReason ?? this.probeReason),
      loudnessSupport: loudnessSupport ?? this.loudnessSupport,
      loudnessProbeReason: clearLoudnessProbeReason
          ? null
          : (loudnessProbeReason ?? this.loudnessProbeReason),
      applyFailed: applyFailed ?? this.applyFailed,
    );
  }
}

/// 均衡器状态机：负责探测、下发、防抖与持久化。
///
/// 与播放器的关系：真正的 setProperty 在 [EqualizerBackend] 里，本类只做
/// 状态与调度，因此可以完全用假后端单测。
class EqualizerController extends Notifier<EqualizerUiState> {
  Timer? _debounce;

  /// 最近一次已下发的 af（避免重复下发同一条链，每次重设都会重建滤波图，
  /// 在播放中会造成可闻的咔哒声）。
  String? _lastPushedAf;

  /// 均衡器 / 响度归一探测各自单飞：同一滤镜的并发调用复用同一次在途探测。
  Future<void>? _probeInFlight;
  Future<void>? _loudnessProbeInFlight;

  /// 两种滤镜的探测共用一条串行队列。
  ///
  /// 探测会临时改写 mpv 的 `af` 再恢复原值：均衡器探针与响度归一探针并发
  /// 跑时，一方会把另一方写的探针值读成「写入成功」，`af` 还可能被留在
  /// 对方的探针链上。因此不管哪种探测，都必须一个跑完再跑下一个。
  Future<void> _probeQueue = Future<void>.value();

  /// 把一次探测排进串行队列；前一个探测失败不阻断后面的探测。
  Future<void> _serializedProbe(Future<void> Function() body) {
    final next = _probeQueue.then((_) => body());
    _probeQueue = next.catchError((Object _) {});
    return next;
  }

  @override
  EqualizerUiState build() {
    // 只读一次初值，**不能 watch**：本控制器每次改设置都会通过 _persist
    // 写回 equalizerConfigProvider，watch 会导致「写设置 → provider 变化 →
    // Notifier 重建 → support/probeReason 这些非持久化状态被清空」，
    // 表现为探测明明成功、下发却因为 supported 又变回 unknown 而静默跳过。
    final config = ref.read(equalizerConfigProvider);
    ref.onDispose(() {
      // 只做定时器清理，**不读 state、不碰 ref**：Riverpod 3 在 onDispose
      // 回调里访问 Notifier.state 会断言失败（"Cannot use Ref or modify
      // other providers inside life-cycles"）。
      //
      // 因此最后一次未落盘的改动靠 [_persistDebounced] 的短间隔兜住：
      // 拖动停顿 400ms 就会落盘，用户拖完立刻切页的窗口极小，且下次进入
      // 页面时内存状态仍是正确的。
      _debounce?.cancel();
      _debounce = null;
      _persistTimer?.cancel();
      _persistTimer = null;
    });
    return EqualizerUiState(
      enabled: config.enabled,
      gains: config.gains,
      preset: EqualizerPreset.fromKey(config.presetKey),
    );
  }

  /// 取得后端。测试通过 override 注入假实现。
  EqualizerBackend get _backend => ref.read(equalizerBackendProvider);

  /// 惰性探测一次；已探测过就直接返回缓存结果。
  ///
  /// 不在启动路径上调用：探测要写 mpv 属性，用户可能永远不打开均衡器页面。
  /// 均衡器与响度归一两个滤镜一起探测：它们共用同一条 `af` 链，下发前
  /// 需要知道各自能不能用。
  Future<void> ensureProbed() async {
    if (!state.probed) {
      await _singleFlightProbe();
    }
    await ensureLoudnessProbed();
    // 刻意不在这里下发：探测会临时改 af 再恢复，而调用方（打开开关 / 启动
    // 恢复）本来就紧跟一次 _push(force: true)。在这里再下发一次会让每次
    // 打开均衡器都重建两次滤波图。
  }

  /// 均衡器探测单飞：并发调用复用同一次在途探测。
  Future<void> _singleFlightProbe() {
    final existing = _probeInFlight;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _serializedProbe(_doProbe).whenComplete(() {
      if (identical(_probeInFlight, future)) _probeInFlight = null;
    });
    _probeInFlight = future;
    return future;
  }

  Future<void> _doProbe() async {
    final result = await _backend.probe();
    state = state.copyWith(support: result.support, probeReason: result.reason);
  }

  /// 单独探测响度归一（`dynaudnorm`）是否可用；同样只探一次。
  ///
  /// 播放设置页打开时就调用它：用户不必先打开均衡器页面才能知道响度
  /// 归一能不能用，开关才能按探测结果置灰并给出原因。
  Future<void> ensureLoudnessProbed() async {
    if (state.loudnessProbed) return;
    await _singleFlightLoudnessProbe();
  }

  /// 响度归一探测单飞：与均衡器探测同理，并与它共用串行队列避免踩踏 af。
  Future<void> _singleFlightLoudnessProbe() {
    final existing = _loudnessProbeInFlight;
    if (existing != null) return existing;
    late final Future<void> future;
    future = _serializedProbe(_doLoudnessProbe).whenComplete(() {
      if (identical(_loudnessProbeInFlight, future)) {
        _loudnessProbeInFlight = null;
      }
    });
    _loudnessProbeInFlight = future;
    return future;
  }

  Future<void> _doLoudnessProbe() async {
    final result = await _backend.probeLoudness();
    state = state.copyWith(
      loudnessSupport: result.support,
      loudnessProbeReason: result.reason,
    );
    // 内核缺 dynaudnorm 时，已保存的「开启」只是个空开关：关掉并落盘，
    // 免得界面显示开着却永远不生效，用户也没法把它关回去。
    if (result.support == EqualizerSupport.unsupported &&
        ref.read(loudnessNormalizationProvider)) {
      await ref.read(loudnessNormalizationProvider.notifier).set(false);
    }
  }

  /// 打开/关闭均衡器。
  Future<void> setEnabled(bool value) async {
    state = state.copyWith(enabled: value);
    _persist();
    if (value) {
      await ensureProbed();
      // 探测可能刚把 af 恢复成原值，这里必须再下发一次真实增益。
      await _push(force: true);
    } else {
      // 不能直接 clear：响度归一可能还开着，它和均衡器共用 af 链。
      // 交给 _push 按「平坦增益 + 当前响度开关」重算，全关时它才会清空。
      await _push(force: true);
    }
  }

  /// 切换预设。
  Future<void> applyPreset(EqualizerPreset preset) async {
    state = state.copyWith(
      gains: List<double>.from(preset.gains),
      preset: preset,
    );
    _persist();
    if (!state.enabled) return;
    // 用户可能在探测完成前就点了预设（页面刚打开、探测还在异步跑）。
    // 不主动等一次，_push 会因为 supported 还是 unknown 而静默跳过。
    await ensureProbed();
    await _push();
  }

  /// 用户手动拖动某一频段。
  ///
  /// [immediate] 为 false 时只更新内存并启动防抖（拖动过程中）；
  /// 为 true 时立即下发（松手）。UI 应严格按这个约定调用，否则会给 mpv
  /// 每帧重设一次滤波图，导致爆音。
  Future<void> setGain(int index, double gain, {bool immediate = false}) async {
    if (index < 0 || index >= kEqualizerBandCount) return;
    final next = List<double>.from(state.gains);
    next[index] = gain.clamp(-kEqualizerGainLimit, kEqualizerGainLimit);
    state = state.copyWith(
      gains: next,
      preset: EqualizerPreset.match(next),
      clearPreset: EqualizerPreset.match(next) == null,
    );
    // 拖动过程中不逐帧落盘：一次拖动可能触发上百次 setGain，每次都写盘会
    // 让写队列堆积、并反复重写整份 settings.json。内存态已最新，等松手
    // （immediate）或防抖结束再落盘即可。
    if (immediate) {
      _persist();
    } else {
      _persistDebounced();
    }
    if (!state.enabled) return;
    if (immediate) {
      _debounce?.cancel();
      await ensureProbed();
      await _push();
    } else {
      _schedulePush();
    }
  }

  /// 全部重置为平坦。
  Future<void> reset() async {
    state = state.copyWith(
      gains: kEqualizerFlatGains,
      preset: EqualizerPreset.flat,
    );
    _persist();
    if (!state.enabled) return;
    await ensureProbed();
    await _push();
  }

  /// 播放器重建后（冷启动）由上层调用，把已保存的设置重新下发。
  ///
  /// af 是播放器实例级属性，新实例里是空的；不重新下发的话，用户看到的
  /// 是「开关开着但没效果」。
  Future<void> reapplyAfterPlayerReady() async {
    // 响度归一可能单独开着（均衡器关闭）：这时也要下发，否则新实例里
    // 响度归一同样失效。
    final normalize = ref.read(loudnessNormalizationProvider);
    if (!state.enabled && !normalize) return;
    await ensureProbed();
    await _push(force: true);
  }

  /// 响度归一开关变化后重新下发滤镜链。
  ///
  /// 由设置页在切换开关后调用。不监听 provider 自动重推，是因为
  /// `_push` 需要探测结果（`supported`），而探测是惰性的——设置页已经
  /// 打开过均衡器页面时才有值。调用方负责先 `ensureProbed()`。
  Future<void> onLoudnessChanged() async {
    final normalize = ref.read(loudnessNormalizationProvider);
    // 两者都关时只需要清空滤镜链，不必探测。
    if (!normalize && !state.enabled) {
      await _backend.clear();
      _lastPushedAf = '';
      return;
    }
    await ensureProbed();
    await _push(force: true);
  }

  void _schedulePush() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 120), () {
      unawaited(_push());
    });
  }

  Future<void> _push({bool force = false}) async {
    // 响度归一与均衡器共用同一条 af 链：这里必须把它算进来，否则关掉均衡器
    // 时会连响度归一一起清掉，而用户并没有关它。
    //
    // 但只有 dynaudnorm 探测通过才拼进链里：缺滤镜时 mpv 会整条 af 写失败，
    // 连均衡器也会一起没声。
    final normalize =
        ref.read(loudnessNormalizationProvider) && state.loudnessSupported;
    // 均衡器不支持不能当作总开关：内核可能只带 dynaudnorm 而不带 equalizer，
    // 这时仍要下发仅含 dynaudnorm 的链。
    // 关闭时 gains 仍保留着用户上次的配置（下次打开要恢复），但**不能**
    // 下发——否则「关掉均衡器」在听感上毫无变化。这里按 enabled 折算成平坦。
    // 均衡器本身不支持时同样不能把增益拼进链里，否则整条 af 都会写失败。
    // 两者都无可用滤镜时 af 为空串，照样走下面的清空路径：探测会把探针链
    // 写进 af 再恢复，万一有残留必须清掉（与支持时的「全关即清空」一致）。
    final gains = state.enabled && state.supported
        ? state.gains
        : const <double>[];
    final af = buildAudioFilter(gains, normalizeLoudness: normalize);
    if (!force && af == _lastPushedAf) return;
    _lastPushedAf = af;
    final ok = af.isEmpty
        ? await _clearAndReport()
        : await _backend.apply(gains, normalizeLoudness: normalize);
    if (!ok) {
      AppLogger.instance.warn(
        LogModule.playback,
        '均衡器设置未生效',
        fields: {'af': elide(af, max: 80)},
      );
      state = state.copyWith(applyFailed: true);
    } else if (state.applyFailed) {
      state = state.copyWith(applyFailed: false);
    }
  }

  Future<bool> _clearAndReport() async {
    try {
      await _backend.clear();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 持久化当前状态。
  ///
  /// **刻意不等落盘**：拖滑杆是高频交互，同步等一次文件写入会让每一帧都
  /// 卡在 IO 上。内存状态已经更新，设置页读的是同一份内存，落盘慢一拍
  /// 不影响体验；真正需要「写完再走」的场景（备份恢复）不走这里。
  ///
  /// 写盘失败不能让 Future 悬着抛成未捕获异常：这里统一吞掉并记日志，
  /// 下一次任何交互都会再写一次，没什么可补救的。
  void _persist() {
    _persistTimer?.cancel();
    _persistTimer = null;
    final config = EqualizerConfig(
      enabled: state.enabled,
      gains: state.gains,
      presetKey: state.preset?.name,
    );
    unawaited(
      ref.read(equalizerConfigProvider.notifier).set(config).catchError((
        Object e,
      ) {
        AppLogger.instance.debug(
          LogModule.playback,
          '均衡器设置落盘失败',
          fields: {'kind': describeError(e)},
        );
      }),
    );
  }

  Timer? _persistTimer;

  /// 拖动过程中的落盘：合并成一次，松手后再落最终值。
  void _persistDebounced() {
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 400), _persist);
  }
}

/// 后端实例：默认取自当前播放器，测试里 override 成假实现。
final equalizerBackendProvider = Provider<EqualizerBackend>((ref) {
  return ref.watch(audioPlayerProvider).equalizerBackend;
});

final equalizerControllerProvider =
    NotifierProvider<EqualizerController, EqualizerUiState>(
      EqualizerController.new,
    );
