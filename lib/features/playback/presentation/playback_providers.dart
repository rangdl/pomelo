import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/platform/window_host.dart';
import '../../../shared/settings/equalizer.dart';
import '../../../shared/settings/lock_screen_lyric.dart';
import '../../../shared/settings/loudness_normalization.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../../plugins/application/plugin_content_service.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../library/presentation/library_data_providers.dart';
import '../application/equalizer_controller.dart';
import '../data/audio_player_service.dart';
import '../data/lrc_parser.dart';
import '../data/media_proxy_server.dart';
import '../data/playback_store.dart';
import '../domain/play_mode.dart';
import '../domain/play_queue.dart';
import '../application/active_playback_output.dart';
import '../application/playback_orchestrator.dart';
import '../domain/playback_output.dart';
import '../domain/playback_position_sampler.dart';
import '../domain/playback_snapshot.dart';

// 启动快照的注入点定义在 domain 层，这里重新导出：
// 既有调用方仍从 playback_providers.dart 取，不必改 import。
export '../domain/playback_snapshot.dart';

// ---------------------------------------------------------------------------
// 当前播放
// ---------------------------------------------------------------------------

class NowPlaying extends Notifier<Track?> {
  @override
  Track? build() {
    // 恢复上次播放的当前曲目（仅用于展示，不自动开声）。
    final snap = ref.watch(playbackSnapshotInitializerProvider);
    if (snap != null && snap.queue.isNotEmpty) {
      final item = snap.queue[snap.index];
      // 重启后引擎里没有媒体：把上次的进度连同曲目 id 交给播放器兜底，
      // 进度条与歌词才不会停在开头；首次播放时再 seek 回去。
      //
      // 时长也要一并给：有些插件的条目本身不带时长（酷狗等），冷启动时既
      // 没有引擎也没有元信息，总时长就会显示 00:00。快照里的时长是上次
      // 真实播放时引擎解析出来的，比条目字段可靠。
      if (snap.position > Duration.zero || snap.duration != null) {
        ref
            .read(audioPlayerProvider)
            .setResumeState(
              item.identity,
              snap.position,
              duration: snap.duration ?? item.duration,
            );
      }
      return item;
    }
    return null;
  }

  void set(Track? item) => state = item;
}

final nowPlayingProvider = NotifierProvider<NowPlaying, Track?>(NowPlaying.new);

// ---------------------------------------------------------------------------
// 队列与播放模式
// ---------------------------------------------------------------------------

final playQueueProvider = NotifierProvider<PlayQueue, List<Track>>(
  PlayQueue.new,
);

class PlayModeNotifier extends Notifier<PlayMode> {
  @override
  PlayMode build() =>
      ref.watch(playbackSnapshotInitializerProvider)?.mode ?? PlayMode.listLoop;

  void cycle() {
    state = PlayMode.values[(state.index + 1) % PlayMode.values.length];
  }

  void set(PlayMode mode) => state = mode;
}

final playModeProvider = NotifierProvider<PlayModeNotifier, PlayMode>(
  PlayModeNotifier.new,
);

// ---------------------------------------------------------------------------
// 播放器
// ---------------------------------------------------------------------------

/// 播放器服务（应用生命周期内单例）。
///
/// 真实实例由 `main()` 通过 `AudioService.init(...)` 创建后以 override 注入，
/// 这样才能把播放下沉到前台 Service（后台/锁屏可控）。未 override 时
/// （例如单元测试）会抛错，提示必须注入。
final audioPlayerProvider = Provider<AudioPlayerService>((ref) {
  throw UnimplementedError('audioPlayerProvider 需在 ProviderScope 中 override');
});

/// 统一播放输出：本地播放委托给 [AudioPlayerService]，投送到远端设备时
/// 切换到远端目标。UI、快捷键、持久化与统计统一读这个 provider，不关心
/// 背后是本地引擎还是 DLNA 渲染器。
final playbackOutputProvider = Provider<PlaybackOutput>((ref) {
  final output = ActivePlaybackOutput(ref.watch(audioPlayerProvider));
  ref.onDispose(output.dispose);
  return output;
});

/// 远端投送目标工厂（由 `app/` 装配层注入，避免 `playback` 反向依赖 `dlna`）。
/// 未注入时无法投送远端设备。
final remoteTargetFactoryProvider = Provider<RemoteTargetFactory?>(
  (ref) => null,
);

/// 远端投送媒体规划器（由 `app/` 装配层注入）。
final remoteMediaPlannerProvider = Provider<RemoteMediaPlanner?>((ref) => null);

/// 打开远端设备选择并投送当前曲目（由 `app/` 装配层注入，避免
/// `features/playback` 反向依赖 `features/dlna`）。未注入时入口不可用。
typedef RemoteCastPicker = Future<void> Function(BuildContext context);

final remoteCastPickerProvider = Provider<RemoteCastPicker?>((ref) => null);

/// 播放链接缓存端口（由 `main()` 启动时注入具体实现）。
///
/// 业务代码通过这个 provider 读写链接缓存，不再直接读取全局
/// `MediaLinkCache.instance`；未注入时返回 null（单测/纯逻辑场景）。
final mediaLinkStoreProvider = Provider<MediaLinkStore?>((ref) => null);

/// 本地媒体代理服务端口（由 `main()` 启动后注入）。
///
/// 业务代码通过这个 provider 获取代理实例，不再直接读取全局
/// `MediaProxyServer.instance`；未注入时返回 null（回退直连远端地址）。
final mediaProxyServerProvider = Provider<MediaProxyServer?>((ref) => null);

// ---------------------------------------------------------------------------
// 取链阶段 / 乐观播放态
// ---------------------------------------------------------------------------

/// 当前播放所处的阶段，用于在播放控件上展示取链进度。
///
/// 全部阶段都来自**本地代理的进度回调**——播放器不知道命中缓存、链接缓存
/// 还是现取链，不该自己猜。
///
/// 「引擎正在加载」不在这里：那是 mpv 的真实状态（`buffering`），由播放
/// 按钮直接读 `AudioPlayerService.buffering`，不经过本状态机。
sealed class PlaybackStage {
  const PlaybackStage();

  /// 空闲：没有进行中的取链流程。
  static const PlaybackStage idle = IdleStage();

  /// 本轮播放已发起，还在等代理第一条进度。
  ///
  /// **不显示任何文案**——它不是人给界面编的状态，只是「进度通道已打开」
  /// 的标记：代理的进度回调只在忙碌态才被采纳（见 [acceptProgress]），
  /// 没有这个起点，第一条「命中缓存 / 开始取链」就会被当成迟到通知丢掉。
  static const PlaybackStage preparing = PreparingStage();

  /// 本地缓存命中：直接读盘，几乎瞬时。
  static const PlaybackStage cacheFile = CacheFileStage();

  /// 播放链接缓存命中：正在向上游请求音频。
  static const PlaybackStage cacheLink = CacheLinkStage();

  /// 正在向来源插件获取播放链接。
  static const PlaybackStage resolving = ResolvingStage();

  /// 缓存的播放链接已过期，正在重新获取。
  static const PlaybackStage linkExpired = LinkExpiredStage();

  /// 取链失败（含兜底），本次播放已放弃。
  static const PlaybackStage failed = FailedStage();

  /// 展示在播放控件上的文案；[idle] 为空，表示不占用该行。
  String get label;

  /// 是否处于「引擎里还没有可播媒体」的过渡态。
  ///
  /// 用于播放按钮显示加载圈：这段里 mpv 还没拿到新媒体，`buffering` 帮不上忙
  /// （open 的 stop 阶段会被重置为 false），只能靠代理这条链路的状态兜住。
  bool get isBusy => this is! IdleStage && this is! FailedStage;
}

class IdleStage extends PlaybackStage {
  const IdleStage();
  @override
  String get label => '';
}

/// 见 [PlaybackStage.preparing]：只占位，不显示文案。
class PreparingStage extends PlaybackStage {
  const PreparingStage();
  @override
  String get label => '';
}

class CacheFileStage extends PlaybackStage {
  const CacheFileStage();
  @override
  String get label => '正在加载缓存…';
}

class CacheLinkStage extends PlaybackStage {
  const CacheLinkStage();
  @override
  String get label => '正在请求音频…';
}

class ResolvingStage extends PlaybackStage {
  const ResolvingStage();
  @override
  String get label => '获取播放链接…';
}

class LinkExpiredStage extends PlaybackStage {
  const LinkExpiredStage();
  @override
  String get label => '播放链接过期，正在重新获取…';
}

class FailedStage extends PlaybackStage {
  const FailedStage();
  @override
  String get label => '获取播放链接失败';
}

/// 正在走兜底：带上当前尝试的插件名。
class FallbackStage extends PlaybackStage {
  const FallbackStage({
    required this.pluginName,
    this.index = 1,
    this.total = 1,
  });

  final String pluginName;
  final int index;
  final int total;

  /// 文案取「换源：插件名」：这是对用户真正有意义的信息。
  /// 序号/总数只用于日志，不占播放控件的显示宽度。
  @override
  String get label => pluginName.isEmpty ? '换源…' : '换源：$pluginName';
}

class PlaybackStageNotifier extends Notifier<PlaybackStage> {
  Timer? _resetTimer;

  /// 忙碌态的最长驻留时间。
  ///
  /// 取链进度来自代理的异步回调，任何一条路径漏了复位都会让文案常驻、
  /// 刷新按钮一直转圈。这里统一兜底：超过该时间没有任何新进度就回到空闲。
  /// 必须**大于**取链那边的预解析超时（60 秒），否则慢音源还在解析时文案
  /// 就先消失了，用户会以为流程已经结束。
  static const Duration _busyTimeout = Duration(seconds: 75);

  /// 失败文案的展示时长。
  static const Duration _failedTimeout = Duration(seconds: 4);

  @override
  PlaybackStage build() {
    ref.onDispose(() => _resetTimer?.cancel());
    return PlaybackStage.idle;
  }

  void set(PlaybackStage stage) {
    _resetTimer?.cancel();
    _resetTimer = null;
    state = stage;
    if (stage is IdleStage) return;
    // 失败文案展示几秒后自动复位，避免长期占着播放控件的信息位。
    _resetTimer = Timer(
      stage is FailedStage ? _failedTimeout : _busyTimeout,
      () {
        if (ref.mounted && state == stage) state = PlaybackStage.idle;
      },
    );
  }

  /// 只接受「取链仍在进行中」时的进度上报。
  ///
  /// 播放已经开始（阶段已复位为空闲）后，代理仍可能因为并发的 Range 请求
  /// 迟到上报一条进度；若直接采纳，播放页会莫名其妙地又冒出兜底文案，
  /// 刷新按钮也会卡在加载圈上。这里直接丢弃这类迟到通知。
  bool acceptProgress() => state.isBusy;

  void reset() {
    _resetTimer?.cancel();
    _resetTimer = null;
    state = PlaybackStage.idle;
  }
}

final playbackStageProvider =
    NotifierProvider<PlaybackStageNotifier, PlaybackStage>(
      PlaybackStageNotifier.new,
    );

/// 点击播放/暂停时先给出的乐观意图（null 表示以播放器真实状态为准）。
///
/// 取链需要时间，图标若等真实播放状态更新才切换会显得「不跟手」：点击瞬间
/// 先按用户意图显示，等播放器状态追上（或已停止）后自动交还给真实状态。
class PlaybackIntentNotifier extends Notifier<bool?> {
  StreamSubscription<bool>? _sub;

  @override
  bool? build() {
    final output = ref.read(playbackOutputProvider);
    _sub = output.playingStream.listen((actual) {
      final intent = state;
      if (intent == null) return;
      // 真实状态已追上意图，交还控制权。
      if (actual == intent) {
        state = null;
        return;
      }
      // 投送远端时没有本地 loadedId 可参考：真实状态已由远端目标接管，
      // 乐观意图不能残留（否则会一直盖住远端真实状态）。
      if (output.isRemote) {
        state = null;
        return;
      }
      // 切歌途中会短暂出现 playing=false，此时引擎里仍是旧曲，不能误清；
      // 只有引擎里已无加载媒体（stop）才把乐观态交还。
      String? loadedId;
      try {
        loadedId = ref.read(audioPlayerProvider).loadedId;
      } catch (_) {
        // 单测未注入播放器时按「无加载媒体」处理。
      }
      if (!actual && loadedId == null) state = null;
    });
    ref.onDispose(() => _sub?.cancel());
    return null;
  }

  void setOptimistic(bool playing) => state = playing;

  void clear() => state = null;
}

final playbackIntentProvider = NotifierProvider<PlaybackIntentNotifier, bool?>(
  PlaybackIntentNotifier.new,
);

// ---------------------------------------------------------------------------
// 播放状态持久化
// ---------------------------------------------------------------------------

/// 睡眠定时的两种模式。
enum SleepTimerMode {
  /// 到点直接暂停（不管当前曲播到哪）。
  countdown('倒计时'),

  /// 到点不打断，等当前曲**正常播完**再暂停。
  ///
  /// 「正常播完」指走完成事件（引擎事件或位置兜底），不含失败/截断——
  /// 那些情况不该消费这个等待态，否则用户会发现「设了定时但歌被跳走了」。
  endOfTrack('播完当前曲');

  const SleepTimerMode(this.label);

  final String label;
}

/// 睡眠定时器：到点自动暂停播放，并清空状态。
///
/// 两种模式见 [SleepTimerMode]：
/// - 倒计时：到点立即 `pause()`；
/// - 播完当前曲：到点只置一个「等这首结束」的标记，由完成回调消费。
///
/// 剩余时间用独立的 [ValueNotifier] 每秒走字，不走 provider 重建——
/// 每秒 `notifyListeners` 会让整棵播放页重建。
class SleepTimerNotifier extends Notifier<DateTime?> {
  Timer? _timer;
  Timer? _ticker;

  /// 剩余时间（每秒刷新），供 UI 用 `ValueListenableBuilder` 订阅。
  final ValueNotifier<Duration> remaining = ValueNotifier(Duration.zero);

  /// 当前模式；未开启时是 [SleepTimerMode.countdown]。
  SleepTimerMode _mode = SleepTimerMode.countdown;
  SleepTimerMode get mode => _mode;

  /// 「等当前曲播完」的等待态。到点时若模式是 endOfTrack，置为 true。
  bool _waitingForTrackEnd = false;

  /// 是否处于「等当前曲播完」的等待态。
  bool get waitingForTrackEnd => _waitingForTrackEnd;

  @override
  DateTime? build() {
    ref.onDispose(() {
      _timer?.cancel();
      _ticker?.cancel();
      remaining.dispose();
    });
    return null;
  }

  /// 从现在起 [duration] 后暂停。
  void start(
    Duration duration, {
    SleepTimerMode mode = SleepTimerMode.countdown,
  }) {
    _timer?.cancel();
    _ticker?.cancel();
    _mode = mode;
    _waitingForTrackEnd = false;
    state = DateTime.now().add(duration);
    _startTicker();
    _timer = Timer(duration, _fire);
  }

  void _startTicker() {
    _updateRemaining();
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      _updateRemaining();
    });
  }

  void _updateRemaining() {
    final at = state;
    if (at == null) {
      remaining.value = Duration.zero;
      return;
    }
    final left = at.difference(DateTime.now());
    remaining.value = left.isNegative ? Duration.zero : left;
  }

  void _fire() {
    _ticker?.cancel();
    _ticker = null;
    if (_mode == SleepTimerMode.endOfTrack) {
      // 不暂停：置等待态，等完成回调来消费。
      _waitingForTrackEnd = true;
      state = null;
      remaining.value = Duration.zero;
      return;
    }
    _pauseNow();
  }

  /// 消费「等播完」的等待态：若在等待中则暂停并返回 true。
  ///
  /// 由播放完成回调调用。**失败/截断不调用它**——那是异常结束，
  /// 不该被当成「播完了」。
  bool consumeEndOfTrackWait() {
    if (!_waitingForTrackEnd) return false;
    _waitingForTrackEnd = false;
    _pauseNow();
    return true;
  }

  void _pauseNow() {
    ref.read(playbackOutputProvider).pause();
    state = null;
    remaining.value = Duration.zero;
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _ticker?.cancel();
    _ticker = null;
    _waitingForTrackEnd = false;
    state = null;
    remaining.value = Duration.zero;
  }
}

final sleepTimerProvider = NotifierProvider<SleepTimerNotifier, DateTime?>(
  SleepTimerNotifier.new,
);

// ---------------------------------------------------------------------------
// 前后台状态
// ---------------------------------------------------------------------------

/// App 是否在前台。
///
/// 失败自愈用两档退避：前台 1/2/4/8s（用户在看屏幕，等太久会以为卡死），
/// 后台 30/60/120s（没人看屏幕，频繁重试只会耗电与打爆音源接口）。
///
/// 用 Notifier 而不是每次失败时现读 `WidgetsBinding`：`ref.read` 是同步的，
/// 而生命周期状态只能通过回调维护。
class PlaybackForegroundNotifier extends Notifier<bool> {
  @override
  bool build() {
    final observer = _ForegroundObserver((foreground) {
      if (ref.mounted) state = foreground;
    });
    WidgetsBinding.instance.addObserver(observer);
    ref.onDispose(() => WidgetsBinding.instance.removeObserver(observer));
    // 初始值取当前状态：冷启动时前台。
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }
}

class _ForegroundObserver with WidgetsBindingObserver {
  _ForegroundObserver(this.onChanged);

  final void Function(bool foreground) onChanged;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    onChanged(state == AppLifecycleState.resumed);
  }
}

final playbackForegroundProvider =
    NotifierProvider<PlaybackForegroundNotifier, bool>(
      PlaybackForegroundNotifier.new,
    );

/// 监听队列 / 索引 / 当前曲 / 播放模式的变化，落盘到 `library.sqlite`。
///
/// 在 App 顶层 `ref.watch` 一次即可长期生效（keepAlive）。
///
/// 拆成两条通道（见 [PlaybackSnapshot] 与 `PlaybackQueue` / `PlaybackCursors`）：
///
/// | 触发源 | 写什么 |
/// |---|---|
/// | 队列增删 / 排序 / 切歌单 | 队列（`playback_queue`，整体重写） |
/// | 切歌 / 模式变化 | 游标（`playback_cursors`，一行） |
/// | 位置流（约 1s 一次） | 游标，**5s 节流** |
///
/// 位置变化不用防抖：mpv 的 `time-pos` 约 1s 一条，500ms 防抖在连续播放时
/// 反而每次都会触发（1s > 500ms），等于每秒写一次。改成节流——距上次写盘
/// 满 [positionFlushInterval] 立即写，否则挂一个**不重置**的尾随定时器，
/// 保证最后一段进度一定落盘（杀后台不丢）。
final playbackPersistenceProvider = Provider<void>((ref) {
  /// 位置落盘的最小间隔。
  const positionFlushInterval = Duration(seconds: 5);

  Timer? debounce;
  Timer? trailing;
  DateTime? lastPositionWrite;

  /// 位置采样：判断位置流里的一条值该不该记进游标（见
  /// [PlaybackPositionSampler] 的注释，那里解释了切歌窗口的旧曲尾巴）。
  final sampler = PlaybackPositionSampler();

  /// 队列内容是否待写。
  bool queueDirty = false;

  /// 游标是否待写。
  bool cursorDirty = false;

  Duration? resolveDuration() {
    final queue = ref.read(playQueueProvider);
    if (queue.isEmpty) return null;
    final player = ref.read(playbackOutputProvider);
    // 引擎解析出的真实时长优先；拿不到就用条目自带的。
    // 后者可能是空的（酷狗等插件不返回时长），所以必须把前者存下来，
    // 否则冷启动恢复后总时长只能显示 00:00。
    final engineDuration = player.duration;
    final index = ref.read(playQueueProvider.notifier).index;
    final fallback = index >= 0 && index < queue.length
        ? queue[index].duration
        : null;
    final duration = engineDuration > Duration.zero ? engineDuration : fallback;
    return duration != null && duration > Duration.zero ? duration : null;
  }

  /// 写游标（索引 / 位置 / 时长 / 模式）。
  void writeCursor() {
    final queue = ref.read(playQueueProvider);
    if (queue.isEmpty) return;
    final index = ref.read(playQueueProvider.notifier).index;
    if (index < 0 || index >= queue.length) return;
    cursorDirty = false;
    lastPositionWrite = DateTime.now();
    trailing?.cancel();
    trailing = null;
    final player = ref.read(playbackOutputProvider);
    unawaited(
      savePlaybackCursor(
        queueIndex: index,
        // 优先用位置流给出的值：暂停瞬间引擎的 state.position 可能滞后为 0。
        position: sampler.last ?? player.position,
        duration: resolveDuration(),
        mode: ref.read(playModeProvider),
        database: ref.read(libraryDatabaseProvider),
      ),
    );
  }

  /// 写队列结构。用启动时注入的库实例：另开一条连接会和插件仓库抢写锁。
  void flushQueue() {
    final queue = ref.read(playQueueProvider);
    final db = ref.read(libraryDatabaseProvider);
    if (queue.isEmpty) {
      cursorDirty = false;
      unawaited(clearPlaybackSnapshot(database: db));
      return;
    }
    queueDirty = false;
    unawaited(savePlaybackQueue(queue, database: db));
    // 队列变了索引也可能变，游标一并刷新。
    writeCursor();
  }

  /// 位置变化：满 5s 立即写，否则挂不重置的尾随定时器。
  void schedulePositionWrite() {
    final now = DateTime.now();
    final last = lastPositionWrite;
    if (last == null || now.difference(last) >= positionFlushInterval) {
      writeCursor();
      return;
    }
    trailing ??= Timer(positionFlushInterval - now.difference(last), () {
      trailing = null;
      if (cursorDirty) writeCursor();
    });
  }

  /// 立即落盘所有待写内容（生命周期事件 / 销毁时）。
  void flushAll() {
    debounce?.cancel();
    debounce = null;
    trailing?.cancel();
    trailing = null;
    if (queueDirty) flushQueue();
    if (cursorDirty) writeCursor();
    // 链接缓存的 2s 写盘防抖窗口内的最后一次变更也别丢。
    final linkStore =
        ref.read(mediaLinkStoreProvider) ?? MediaLinkCache.instance;
    unawaited(linkStore?.flushNow() ?? Future<void>.value());
  }

  /// 结构类变化（队列 / 模式 / 切歌）合并 500ms，避免拖动队列时连续落盘。
  void scheduleStructural({required bool queue}) {
    if (queue) queueDirty = true;
    cursorDirty = true;
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 500), () {
      debounce = null;
      if (queueDirty) flushQueue();
      if (cursorDirty) writeCursor();
    });
  }

  ref.listen(playQueueProvider, (previous, next) {
    // 队列为空是「用户清空了」，立即处理，不参与合并。
    if (next.isEmpty) {
      debounce?.cancel();
      debounce = null;
      trailing?.cancel();
      trailing = null;
      queueDirty = false;
      cursorDirty = false;
      unawaited(
        clearPlaybackSnapshot(database: ref.read(libraryDatabaseProvider)),
      );
      return;
    }
    // 只增删/重排：曲目列表变了才是队列变化；jumpTo 也复制了列表，
    // 但那种情况队列内容相同，写队列没有意义——这里按内容长度与引用判断。
    final queueChanged = previous == null || !_sameTracks(previous, next);
    scheduleStructural(queue: queueChanged);
  });
  ref.listen(playModeProvider, (previous, next) {
    scheduleStructural(queue: false);
  });
  ref.listen(nowPlayingProvider, (previous, next) {
    // 切歌后旧位置不再适用：清掉并丢弃下一条在途位置（旧曲的尾巴）。
    sampler.onTrackChanged();
    scheduleStructural(queue: false);
  });

  // 播放位置变化不会改任何 provider，必须单独监听：否则暂停在 01:09 时
  // 磁盘上仍是上一次队列变化时的 0，重启后就从 0 开始。
  final player = ref.read(playbackOutputProvider);
  final posSub = player.positionStream.listen((pos) {
    if (!sampler.accept(pos)) return;
    cursorDirty = true;
    schedulePositionWrite();
  });
  ref.onDispose(posSub.cancel);

  final observer = _PlaybackLifecycleObserver(onFlush: flushAll);
  WidgetsBinding.instance.addObserver(observer);
  ref.onDispose(() {
    WidgetsBinding.instance.removeObserver(observer);
    flushAll();
  });
});

/// 队列内容是否一致（按 identity 逐个比较，不比较 Track 对象本身）。
///
/// `jumpTo` 会复制一份列表来触发监听，内容其实没变——那种情况不该重写队列。
///
/// 同一 identity 的曲目也可能来源列表变了（例如「边听边存」归档后追加了
/// 本地来源）：快照里要带上来源，否则重启后队列里缺本地来源，会重新下载。
/// 因此 identity 相同还要比较来源列表。
bool _sameTracks(List<Track> a, List<Track> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (identical(a[i], b[i])) continue;
    if (a[i].identity != b[i].identity) return false;
    if (!_sameSources(a[i].trackSources, b[i].trackSources)) return false;
  }
  return true;
}

bool _sameSources(List<TrackSource> a, List<TrackSource> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].identity != b[i].identity || a[i].id != b[i].id) return false;
  }
  return true;
}

/// 应用生命周期观察者：退后台 / 被系统回收前把待写快照落盘。
class _PlaybackLifecycleObserver with WidgetsBindingObserver {
  _PlaybackLifecycleObserver({required this.onFlush});

  final VoidCallback onFlush;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      onFlush();
    }
  }
}

/// 控制中心 / 锁屏歌词联动：按设置把当前歌词行写入媒体卡的标题或歌手位。
///
/// 仅 iOS 有实际效果；其它平台即使开启也不调用底层，避免无谓开销。
final lockScreenLyricSyncProvider = Provider<void>((ref) {
  if (!ref.read(platformCapabilitiesProvider).isIOS) return;

  final player = ref.read(audioPlayerProvider);
  final output = ref.read(playbackOutputProvider);
  List<LyricLine> lines = const [];
  int lastActive = -1;
  StreamSubscription<Duration>? sub;

  void push(Duration pos) {
    final mode = ref.read(lockScreenLyricModeProvider);
    if (mode == LockScreenLyricMode.off) {
      player.applyLockScreenLyric(mode, null);
      return;
    }
    if (lines.isEmpty) {
      player.applyLockScreenLyric(mode, null);
      return;
    }
    final active = LrcParser.activeIndex(
      lines,
      pos,
      offset: Duration(milliseconds: ref.read(effectiveLyricOffsetProvider)),
    );
    if (active == lastActive) return;
    lastActive = active;
    final line = active >= 0 && active < lines.length ? lines[active] : null;
    final trans = line?.translation;
    // 有翻译时与 MusicFree 一致：原文与翻译分两行推给锁屏。
    final text = line == null
        ? null
        : (trans != null && trans.isNotEmpty
              ? '${line.text}\n$trans'
              : line.text);
    player.applyLockScreenLyric(mode, text);
  }

  void resubscribe() {
    sub?.cancel();
    lastActive = -1;
    sub = output.positionStream.listen(push);
  }

  // 模式变化或切歌：重新评估歌词来源。
  ref.listen(lockScreenLyricModeProvider, (_, _) {
    // 关闭时立即还原原始文本。
    if (ref.read(lockScreenLyricModeProvider) == LockScreenLyricMode.off) {
      player.applyLockScreenLyric(LockScreenLyricMode.off, null);
    }
    push(player.position);
  });

  ref.listen(lyricLinesProvider, (_, next) {
    lines = next.value ?? const [];
    lastActive = -1;
    push(player.position);
  });

  // 偏移改变后当前行可能落到别的行上：清掉去重缓存再推一次，
  // 否则 `active == lastActive` 会直接返回，锁屏要等到下一次换行才更新。
  ref.listen(effectiveLyricOffsetProvider, (_, _) {
    lastActive = -1;
    push(player.position);
  });

  ref.listen(nowPlayingProvider, (_, _) {
    lines = ref.read(lyricLinesProvider).value ?? const [];
    lastActive = -1;
    resubscribe();
    push(Duration.zero);
  });

  lines = ref.read(lyricLinesProvider).value ?? const [];
  resubscribe();

  ref.onDispose(() {
    sub?.cancel();
  });
});

// ---------------------------------------------------------------------------
// 歌词
// ---------------------------------------------------------------------------

/// 用户为当前曲目手动指定的歌词来源 ID；null 表示按默认优先级自动选。
///
/// 只在**当前曲目**内有效：换歌后清空，否则上一首选的来源会套到新歌上，
/// 而新歌未必有那一家插件的歌词。
final preferredLyricSourceProvider =
    NotifierProvider<PreferredLyricSourceNotifier, String?>(
      PreferredLyricSourceNotifier.new,
    );

class PreferredLyricSourceNotifier extends Notifier<String?> {
  @override
  String? build() {
    // 换歌即清空。
    ref.listen(nowPlayingProvider, (previous, next) {
      if (previous?.identity != next?.identity) state = null;
    });
    return null;
  }

  void select(String? sourceId) => state = sourceId;
}

/// 当前曲目可用的歌词来源（供来源选择 UI）。
final lyricSourcesProvider = FutureProvider<List<LyricSourceOption>>((
  ref,
) async {
  final item = ref.watch(nowPlayingProvider);
  if (item == null) return const [];
  return ref.read(pluginContentServiceProvider).listLyricSources(item);
});

/// 用户在「选择歌词」弹窗里选中的具体歌词版本；null 表示自动匹配。
///
/// 与 [preferredLyricSourceProvider] 的区别：那个决定「问哪个插件」，
/// 这个决定「要哪个版本」。两者可以同时存在——指定了版本时版本优先，
/// 因为版本自带产出它的插件 id，来源已经没有意义。
///
/// 换歌即清空：上一首选的具体版本套到新歌上必然是错的。
final pickedLyricCandidateProvider =
    NotifierProvider<PickedLyricCandidateNotifier, LyricCandidate?>(
      PickedLyricCandidateNotifier.new,
    );

class PickedLyricCandidateNotifier extends Notifier<LyricCandidate?> {
  @override
  LyricCandidate? build() {
    ref.listen(nowPlayingProvider, (previous, next) {
      if (previous?.identity != next?.identity) state = null;
    });
    return null;
  }

  /// 选中某一版；传 null 表示恢复自动匹配。
  void select(LyricCandidate? candidate) => state = candidate;
}

/// 当前曲目的解析后歌词（随 nowPlaying 变化自动重新拉取）。
final lyricLinesProvider = FutureProvider<List<LyricLine>>((ref) async {
  final item = ref.watch(nowPlayingProvider);
  if (item == null) return const [];
  final preferred = ref.watch(preferredLyricSourceProvider);
  final picked = ref.watch(pickedLyricCandidateProvider);
  final result = await ref
      .read(pluginContentServiceProvider)
      .fetchLyric(item, preferredSourceId: preferred, pickedCandidate: picked);
  if (result == null || result.content.trim().isEmpty) return const [];

  final lines = LrcParser.parse(
    result.content,
    translation: result.translation,
    romanization: result.romanization,
    wordByWord: result.wordByWord,
  );

  // 逐字歌词是「静默降级」的：插件没返回、格式不对、宿主没解析出来，
  // 表现完全一样——都是没有逐字高亮。用户报「这首歌明明有逐字」时，
  // 这条日志是唯一能区分是哪一环断掉的线索。
  final wordLines = lines.where((l) => l.hasWordTiming).length;
  AppLogger.instance.debug(
    LogModule.lyric,
    '歌词解析结果',
    fields: {
      'plugin': item.pluginId ?? '',
      'source': preferred ?? 'auto',
      'title': elide(item.title, max: 40),
      'lines': '${lines.length}',
      'hasTranslation': '${result.translation != null}',
      'hasRomanization': '${result.romanization != null}',
      // 有 wordByWord 字段但 wordLines 为 0 → 解析没认出来；
      // wordByWord 为空 → 插件压根没返回。
      'wordByWord': result.wordByWord == null
          ? 'none'
          : elide(result.wordByWord!, max: 120),
      'wordLines': '$wordLines',
    },
  );

  return lines;
});

/// 当前曲目实际可用的副标题（翻译 / 音译）是否存在的判定。
///
/// 显示模式要按「用户意图 + 数据可用性」两个维度决定，这里把可用性抽出来，
/// 让 UI 能给不可用的档位置灰。
final lyricSecondaryAvailabilityProvider =
    Provider<({bool hasTranslation, bool hasRomanization})>((ref) {
      final lines = ref.watch(lyricLinesProvider).value ?? const <LyricLine>[];
      return (
        hasTranslation: lines.any(
          (l) => l.translation != null && l.translation!.isNotEmpty,
        ),
        hasRomanization: lines.any(
          (l) => l.romanization != null && l.romanization!.isNotEmpty,
        ),
      );
    });

/// 某曲当前生效歌词行上的按曲偏移（`lyrics.offset_ms`）；无歌词时 0。
///
/// autoDispose：长会话里每切一首歌都会新增一个 family 实例，不释放会只增不减。
final trackLyricOffsetProvider = FutureProvider.autoDispose.family<int, int>((
  ref,
  trackId,
) async {
  return ref.watch(lyricRepositoryProvider).activeOffsetMs(trackId);
});

/// 当前播放曲目的按曲歌词偏移；没有在播曲目或曲目未入库时 0。
final currentTrackLyricOffsetProvider = Provider<int>((ref) {
  final trackId = ref.watch(nowPlayingProvider.select((t) => t?.id));
  if (trackId == null) return 0;
  return ref.watch(trackLyricOffsetProvider(trackId)).value ?? 0;
});

/// 实际生效的歌词偏移 = 全局偏移 + 当前曲目的按曲偏移。
///
/// 歌词高亮、迷你条歌词、锁屏歌词与 Windows 桌面歌词都只读这个值，
/// 不再各自只读全局偏移。
final effectiveLyricOffsetProvider = Provider<int>((ref) {
  return ref.watch(lyricOffsetProvider) +
      ref.watch(currentTrackLyricOffsetProvider);
});

/// 启动时把已保存的均衡器设置重新下发一次。
///
/// `af` 是播放器实例级属性，冷启动后新实例里是空的。没有这一步，用户会看到
/// 「开关是开着的，但明显没效果」——设置页显示开启，声音却是原声。
///
/// 放在首帧之后：探测要读写 mpv 属性，不能让均衡器拖慢白屏。
final equalizerBootstrapProvider = Provider<void>((ref) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final config = ref.read(equalizerConfigProvider);
    // 响度归一可能单独开着（均衡器关闭）：两者共用 af 链，任一开启都要重下发。
    final normalize = ref.read(loudnessNormalizationProvider);
    if (!config.enabled && !normalize) return;
    unawaited(
      ref.read(equalizerControllerProvider.notifier).reapplyAfterPlayerReady(),
    );
  });
});

/// 把播放状态同步到 Windows 任务栏与托盘。
///
/// 只在 Windows 上有实际效果（[windowHostProvider] 在其它平台是空实现），
/// 所以这里不判断平台。
///
/// 任务栏进度条表示**缓冲进度**：加载中显示不确定态，出声后清除。
/// 不用播放进度——那会让任务栏每秒重绘一次，而且用户看进度条的位置本来
/// 就是播放器界面，任务栏重复显示没有意义。
final windowHostSyncProvider = Provider<void>((ref) {
  final host = ref.watch(windowHostProvider);
  if (!host.isSupported) return;

  final player = ref.watch(playbackOutputProvider);
  var lastBuffering = player.buffering;
  final sub = player.bufferingStream.listen((buffering) {
    if (buffering == lastBuffering) return;
    lastBuffering = buffering;
    unawaited(host.setTaskbarProgress(buffering ? 0.5 : null));
  });
  ref.onDispose(sub.cancel);
});
