import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_service/audio_service.dart';
// 只为拿到 Windows 侧的 AUMID 常量与错误回调挂点；`registerWith` 由
// `dartPluginClass` 机制在 Windows 上自动调用，其它平台不会实例化。
import 'package:audio_service_win/audio_service_win.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/settings/lock_screen_lyric.dart';
import '../domain/media_item_duration_sync.dart';
import '../domain/playback_progress_gate.dart';
import 'duck_volume_controller.dart';
import 'equalizer_backend.dart';

/// 打断结束时是否应自动续播。
///
/// 只有「暂停由系统打断造成」且「用户没在暂停期间动过手」两个条件同时
/// 成立才续播：
///
/// | 场景 | interrupted | userPaused | 结果 |
/// |---|---|---|---|
/// | 来电打断 → 挂断 | true  | false | 续播 |
/// | 用户暂停 → 来电 → 挂断 | false | true  | 保持暂停 |
/// | 导航播报打断 → 结束 | true  | false | 续播 |
/// | 拔耳机 | （置 userPaused） | true | 保持暂停 |
///
/// 单独用 `!userPaused` 判断是错的：打断/拔耳机是直接调引擎 pause 的，
/// 不会置 `userPaused`，用户此前的暂停会被打断结束覆盖成「继续播放」。
bool shouldResumeAfterInterruption({
  required bool interrupted,
  required bool userPaused,
  required AudioInterruptionType type,
  required bool playing,
}) =>
    interrupted &&
    !userPaused &&
    type == AudioInterruptionType.pause &&
    !playing;

/// 基于 media_kit + audio_service 的播放器封装。
///
/// 同时承担两个角色：
///   - 对 UI：暴露位置/时长/播放态/错误等流与基础控制；
///   - 对系统：作为 [AudioHandler] 提供通知栏 / 锁屏 / 蓝牙耳机
///     的媒体控制（播放、暂停、上一首、下一首、进度拖动）。
///
/// 解码引擎仍是 media_kit 的 libmpv；audio_service 只负责把控制下沉到前台
/// Service 与 MediaSession，让切后台 / 锁屏后音乐继续播放并可被系统控制。
class AudioPlayerService extends BaseAudioHandler with SeekHandler {
  AudioPlayerService()
    : _player = Player(
        // 均衡器探测与下发要靠读回 `af` 校验，而 mpv 的滤镜初始化失败只会
        // 打一条 warn 日志、不会抛异常。只订阅 error 级别时看不到这条线索，
        // 出问题只能靠猜。提到 warn 的代价是日志量略增，换来可诊断性。
        //
        // [PlayerConfiguration.async] 必须关掉（默认 true）。
        //
        // 开启时 media_kit 的 `_command` / `_setProperty` 走 `mpv_*_async`，
        // 然后 `await` 一个由 mpv 事件循环填充的 `Completer`——**没有超时**。
        // 而 `open` / `stop` / `play` / `seek` 全程持有 `NativePlayer.lock`
        // （static，所有 Player 实例共用）。App 长时间在后台被系统冻结时
        // 事件投递中断，回执永远不来，锁就被永久占住：之后每一首歌的 open
        // 都排在它后面，表现为「回到前台后一直在加载，切歌也放不出来」。
        // 关掉后这两处改走同步的 `mpv_command` / `mpv_set_property`，不再
        // 等回执，锁必然释放；事件循环停摆也不影响命令下发。
        configuration: const PlayerConfiguration(
          logLevel: MPVLogLevel.warn,
          async: false,
        ),
      ) {
    _wireWindowsMediaControls();
    _tuneNetwork();
    _wireStreams();
    _setupAudioSession();
    _wireMpvDiagnostics();
  }

  /// Windows 媒体控制（SMTC）的错误接入运行日志。
  ///
  /// 媒体卡片是「装饰性」的：SMTC 不可用（Windows N 版缺媒体组件）时
  /// 播放照常，但用户会看到「媒体键按了没反应」。没有这条日志，排查时
  /// 连「SMTC 有没有初始化成功」都无从判断。
  void _wireWindowsMediaControls() {
    if (!Platform.isWindows) return;
    AudioServiceWin.onError = (method, message) {
      AppLogger.instance.warn(
        LogModule.playback,
        'Windows 媒体控制调用失败',
        fields: {'method': method, 'reason': elide(message, max: 160)},
      );
    };
    AppLogger.instance.info(
      LogModule.playback,
      'Windows 媒体控制已接入',
      fields: {'aumid': kPomeloAumid},
    );
  }

  /// 均衡器后端（懒创建，首次使用时才探测）。
  EqualizerBackend? _equalizerBackend;

  /// 取得均衡器后端。同一个播放器实例只创建一个。
  EqualizerBackend get equalizerBackend =>
      _equalizerBackend ??= MpvEqualizerBackend(_player);

  /// 把 mpv 的 warn/error 日志转进应用日志，方便诊断滤镜类问题。
  ///
  /// 只转发与音频滤镜相关的行（均衡器、af、lavfi、filter），避免把 mpv
  /// 的其它噪声全部灌进日志文件。
  void _wireMpvDiagnostics() {
    _subs.add(
      _player.stream.log.listen((entry) {
        final text = entry.text.toLowerCase();
        if (!(text.contains('filter') ||
            text.contains('lavfi') ||
            text.contains('equalizer') ||
            text.contains('audio'))) {
          return;
        }
        AppLogger.instance.debug(
          LogModule.playback,
          'mpv ${entry.level}',
          fields: {'prefix': entry.prefix, 'text': elide(entry.text, max: 160)},
        );
      }),
    );
  }

  /// 放宽 mpv 的网络容忍度。
  ///
  /// 默认 `network-timeout` 只有 5 秒，直播式的音频流一旦某个分片慢了就被
  /// 判定为断开、整首歌回到失败态。音源 CDN 抖动、跨境线路慢都很常见，
  /// 这里调大：宁可多等几秒，也不要正在放的歌被打断。
  void _tuneNetwork() {
    final platform = _player.platform;
    // 只有原生后端（libmpv）有这些属性；Web 后端没有，直接跳过。
    if (platform is! NativePlayer) return;
    void apply(String key, String value) {
      // 平台未初始化完成时设置会失败，静默忽略即可：这些只是容错参数，
      // 拿不到也不会影响正常播放。
      platform.setProperty(key, value).catchError((Object e) {
        AppLogger.instance.debug(
          LogModule.playback,
          '设置 mpv 属性失败',
          fields: {'key': key, 'kind': describeError(e)},
        );
      });
    }

    // 网络读取超时（秒）：默认 5，改为 60，容忍慢速分片与跨境线路。
    apply('network-timeout', '60');
    // 读缓冲（秒）：缓冲 30 秒音频再开始播，网络抖动时不容易中断。
    apply('cache-secs', '30');
    // 允许向前/向后缓冲整个文件的后台读取，削峰。
    apply('demuxer-max-bytes', '32MiB');
    apply('demuxer-readahead-secs', '30');
    if (kDebugMode) {
      // 这些属性名写错时 mpv 会静默失败，读回来确认一次，免得「以为调大了」。
      for (final key in const ['network-timeout', 'cache-secs']) {
        platform
            .getProperty(key)
            .then(
              (v) => AppLogger.instance.debug(
                LogModule.playback,
                'mpv 属性已生效',
                fields: {'key': key, 'value': v},
              ),
              onError: (Object e) => AppLogger.instance.debug(
                LogModule.playback,
                '读取 mpv 属性失败',
                fields: {'key': key, 'kind': describeError(e)},
              ),
            );
      }
    }
  }

  final Player _player;

  /// 音频会话：负责申请/释放音频焦点，并把 AudioAttributes 标记为音乐类型。
  ///
  /// 华为等 OEM 的「控制中心媒体卡」会据此判断是否为正在播放的音乐 App；
  /// 不申请焦点时 content type 会是 UNKNOWN，卡片可能只显示「未在播放」。
  AudioSession? _session;
  StreamSubscription<AudioInterruptionEvent>? _interruptSub;
  StreamSubscription<void>? _noisySub;

  /// 系统 duck（闪避，如导航播报）的音量状态机。
  final _duck = DuckVolumeController();

  /// 若当前处于 duck 降音态，还原到降音前的音量。
  void _restoreDuckedVolume() {
    final restore = _duck.onDuckEnd(_player.state.volume);
    if (restore != null) _player.setVolume(restore);
  }

  Future<void> _setupAudioSession() async {
    try {
      final session = await AudioSession.instance;
      // 声明为音乐播放：content type = music，usage = media。
      await session.configure(const AudioSessionConfiguration.music());
      _session = session;

      // 来电/其它 App 抢占焦点时暂停；短暂打断（如导航播报）结束后恢复。
      _interruptSub = session.interruptionEventStream.listen((event) {
        if (!event.begin) {
          // 打断结束：先把 duck 期间降下去的音量还原，再处理播放恢复。
          _restoreDuckedVolume();
          // 只在「这次暂停是系统打断造成的」且用户没动过手时恢复。
          if (shouldResumeAfterInterruption(
            interrupted: _interrupted,
            userPaused: _userPaused,
            type: event.type,
            playing: _player.state.playing,
          )) {
            _interrupted = false;
            _player.play();
          }
          return;
        }
        if (event.type == AudioInterruptionType.duck) {
          _player.setVolume(_duck.onDuckStart(_player.state.volume));
        } else {
          // pause / unknown：直接暂停，避免和其它音频混播。
          // 记下「这次是系统打断」，打断结束后才有依据决定是否续播。
          if (_player.state.playing) {
            _interrupted = true;
            _player.pause();
          }
        }
      });

      // 拔耳机等 becoming noisy 事件：暂停。
      //
      // 同样置 `_interrupted`：拔耳机后打断结束会自动续播，声音直接外放，
      // 是用户最不希望发生的情况之一。置位后「用户没动过手才恢复」的
      // 判据仍然成立，但拔耳机属于「用户主动停止外放」，不应自动恢复，
      // 因此这里额外把 `_userPaused` 也置上。
      _noisySub = session.becomingNoisyEventStream.listen((_) {
        if (_player.state.playing) {
          _userPaused = true;
          _player.pause();
        }
      });
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.playback,
        '音频会话初始化失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  /// 申请音频焦点（播放前调用）。
  Future<void> _requestFocus() async {
    try {
      await _session?.setActive(true);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '申请音频焦点失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 释放音频焦点（暂停/停止后调用）。
  Future<void> _abandonFocus() async {
    try {
      await _session?.setActive(false);
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '释放音频焦点失败',
        fields: {'kind': describeError(e)},
      );
    }
  }

  // 供 UI 直接消费的细粒度流（与 audio_service 的 playbackState 并行存在）。

  /// 恢复的进度：应用重启后引擎里没有媒体，position 恒为 0。
  ///
  /// 记录上次退出时的位置与对应曲目，UI 与歌词在没有真实媒体前以此为起点，
  /// 首次真正播放这首歌时由上层 seek 回这里。
  Duration _resumePosition = Duration.zero;

  /// 恢复进度只对这首歌有效，播别的歌不能用它兜底。
  String? _resumeItemId;

  /// 恢复曲目的总时长（来自曲目元信息）。重启后引擎无媒体，
  /// 引擎自报时长为 0，用它兜底才能显示「当前位置 / 总时长」。
  Duration? _resumeDuration;

  /// 设置恢复状态（启动时由快照注入）。
  void setResumeState(String id, Duration position, {Duration? duration}) {
    _resumeItemId = id;
    _resumePosition = position.isNegative ? Duration.zero : position;
    _resumeDuration = duration;
  }

  /// 该曲目是否需要从恢复进度续播；不需要时返回 null。
  Duration? resumePositionFor(String id) {
    if (id.isEmpty || id != _resumeItemId) return null;
    return _resumePosition > Duration.zero ? _resumePosition : null;
  }

  /// 清空恢复进度（已经真正 seek 过之后调用）。
  void clearResumeState() {
    _resumePosition = Duration.zero;
    _resumeItemId = null;
    _resumeDuration = null;
  }

  /// UI 看到的位置：引擎里没有加载媒体时用恢复进度兜底。
  Duration get displayPosition {
    final live = _player.state.position;
    if (_loadedId != null) return live;
    return _resumePosition > live ? _resumePosition : live;
  }

  /// 播放位置流。
  ///
  /// 订阅瞬间先补发一次「当前值」：mpv 的位置流只在播放推进时发射，
  /// 暂停后进入播放页新订阅时拿不到任何值，进度条与歌词会一起停在 0。
  ///
  /// [_positionCtrl] / [_durationCtrl] 是 mpv 单订阅流的唯一转发出口：
  /// 由 [_wireStreams] 负责喂数据，UI 与持久化监听都订阅这里的广播流。
  final StreamController<Duration> _positionCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> _durationCtrl =
      StreamController<Duration>.broadcast();

  Stream<Duration> get positionStream => _positionStream;
  late final Stream<Duration> _positionStream = _withCurrent(
    _positionCtrl.stream,
    () => displayPosition,
  );

  Stream<Duration> get durationStream => _durationStream;
  late final Stream<Duration> _durationStream = _withCurrent(
    _durationCtrl.stream,
    () => effectiveDuration,
  );
  Stream<bool> get playingStream => _player.stream.playing;
  Stream<bool> get bufferingStream => _player.stream.buffering;
  Stream<bool> get completedStream => _player.stream.completed;
  Stream<double> get volumeStream => _player.stream.volume;

  /// 播放速度流（倍速面板用）。
  ///
  /// 不直接暴露 mpv 的 rate 流：`setSpeed` 会把范围夹到 [minSpeed]–[maxSpeed]，
  /// UI 侧拿到的必须是夹过之后的值，否则滑块与实际速率对不上。
  Stream<double> get speedStream => _speedCtrl.stream;
  final StreamController<double> _speedCtrl =
      StreamController<double>.broadcast();

  /// 包一层：每次订阅先发射 [current]，再转发源流事件。
  ///
  /// [source] 必须是广播流（[positionStream] 的来源已是广播），否则多订阅者
  /// 会互斥——mpv 原始流只能被 [_wireStreams] 订阅一次。
  static Stream<T> _withCurrent<T>(Stream<T> source, T Function() current) {
    return Stream<T>.multi((controller) {
      controller.add(current());
      final sub = source.listen(
        controller.add,
        onError: controller.addError,
        onDone: controller.close,
      );
      controller.onCancel = sub.cancel;
    });
  }

  /// 有效时长：优先用引擎（mpv）解析出的真实时长；拿不到时（部分网络流
  /// 解析不出容器时长，会一直是 0）退回媒体元信息里带的时长，保证进度条
  /// 可拖动、总时长有显示。
  ///
  /// 注意：部分流 mpv 不再发射 duration 事件，UI 侧应把 [effectiveDuration]
  /// 作为 StreamBuilder 的 initialData，否则兜底值不会被渲染。
  Stream<Duration> get effectiveDurationStream => _durationStream;

  Duration get effectiveDuration {
    final d = _player.state.duration;
    if (d > Duration.zero) return d;
    final meta = mediaItem.value?.duration;
    if (meta != null && meta > Duration.zero) return meta;
    // 重启后既没有媒体也没有 MediaItem：用恢复曲目自带的时长兜底。
    return _resumeDuration ?? Duration.zero;
  }

  Duration get position => _player.state.position;
  Duration get duration => _player.state.duration;

  /// 引擎是否正在缓冲（mpv 的真实状态，非人为标记）。
  ///
  /// 播放按钮据此显示环形进度：取链中、以及 open 之后等首帧，mpv 都会报
  /// buffering=true，出声后自动转 false。不需要上层再自己维护一个「加载中」。
  bool get buffering => _player.state.buffering;

  /// mpv 已缓存到的位置。>0 说明链路真的通了、拿到并写进了数据。
  Duration get buffered => _player.state.buffer;
  bool get playing => _player.state.playing;
  double get volume => _player.state.volume;

  dynamic _completedSub;
  final List<StreamSubscription> _subs = [];

  /// 当前曲目在队列中的位置（由上层通过 [updateQueueIndex] 同步）。
  int _queueIndex = 0;

  /// 播放进度闸门：位置兜底触发完成 + 装载期回退抑制。
  final PlaybackProgressGate _progressGate = PlaybackProgressGate();

  /// 最后一次有效的位置采样（仅在真正播放时更新）。
  ///
  /// `completed` 到达时 mpv 的 `time-pos` 可能已被清零或停在曲尾，直接读
  /// 实时值不可靠。这里缓存「最后一次推进中的位置」，供上层判断是否
  /// 「提前结束」（见 [PlaybackCompleted]）。
  Duration _lastProgressPosition = Duration.zero;

  /// 本曲是否已由引擎报过 completed（避免兜底重复触发）。
  bool _engineReportedCompleted = false;

  /// 播放完成回调（上层据此按播放模式自动切歌）。
  ///
  /// 回调带上本次完成的事实快照：引擎报的位置、时长、最后一次推进到的位置。
  /// 上层据此区分「正常播完」与「流被截断」——后者不该当作播完跳下一首。
  void Function(PlaybackCompleted event)? onPlaybackCompleted;

  /// 本曲位置是否已经推进过（每曲只报一次「真的播出来了」）。
  bool _hasAdvanced = false;

  /// 本曲确实出声了：位置从 0 开始推进到了非零值。
  ///
  /// 这是比「open 返回成功」严格得多的判据，用于让代理的连续失败计数归零。
  /// 不订阅 mpv 的 error 流、也不看 `playing`：前者噪声太大，后者在 mpv 还没
  /// 真正拉流时就已经是 true。
  void Function()? onPlaybackAdvanced;

  void _wireStreams() {
    // mpv 的位置/时长流是单订阅的，整个应用只能 listen 一次：
    // 这里统一订阅，既广播给系统状态栏，也转发给 UI 用的广播流。
    _subs.add(
      _player.stream.position.listen((v) {
        // 装载期的假回退（open 后位置从 0 重新计数、刷新链接后尚未 seek 到位）
        // 不往外发：否则进度条闪回 0:00、歌词滚回开头。
        if (_progressGate.shouldSuppressRewind(v)) return;
        if (_player.state.playing && v > _lastProgressPosition) {
          _lastProgressPosition = v;
        }
        // 位置真的在推进 = 引擎确实从链路里读到了数据并解码出来。
        //
        // 这是**唯一**可靠的「放出来了」信号：`open()` 返回只说明命令发出去
        // 了，`playing == true` 也只是「已下发播放指令」，两者都能在 mpv 根本
        // 没去拉流时成立。只有位置推进说明音频数据真的被读到并播了出来。
        // 用于给代理的连续失败计数归零，以及标记本曲已进入可播状态。
        if (v > Duration.zero && !_hasAdvanced) {
          _hasAdvanced = true;
          onPlaybackAdvanced?.call();
        }
        _positionCtrl.add(v);
        _broadcastPositionOnly();
        // 位置兜底：completed 事件偶发丢失时，靠位置到达曲尾补一次完成。
        if (_progressGate.shouldFireCompletion(
          playing: _player.state.playing,
          position: v,
          duration: effectiveDuration,
          engineReportedCompleted: _engineReportedCompleted,
        )) {
          AppLogger.instance.warn(
            LogModule.playback,
            '位置已到曲尾但未收到 completed，按完成处理',
            fields: {
              'position': v.toString(),
              'duration': effectiveDuration.toString(),
            },
          );
          _emitCompleted(position: v, viaFallback: true);
        }
      }),
    );
    _subs.add(
      _player.stream.duration.listen((v) {
        _durationCtrl.add(v);
        _syncMediaItemDuration();
        _broadcastState();
      }),
    );
    _subs.add(_player.stream.buffer.listen((_) => _broadcastPositionOnly()));
    _subs.add(_player.stream.buffering.listen((_) => _broadcastState()));
    _subs.add(_player.stream.playing.listen((_) => _broadcastState()));

    _completedSub = _player.stream.completed.listen((done) {
      if (!done) return;
      _engineReportedCompleted = true;
      _broadcastState();
      _emitCompleted(position: _lastProgressPosition, viaFallback: false);
    });
    // 不订阅 stream.error：mpv 的 error 日志混着大量可恢复的瞬时错误，
    // 据此停引擎会误伤正常播放。确定的失败由 open() 抛异常处理。
  }

  /// 向上层发出一次「播放完成」。
  ///
  /// [position] 是本次完成时的有效播放位置：事件路径用缓存值（mpv 的实时
  /// 位置在 completed 时可能已被清零），兜底路径用触发它的那次采样。
  void _emitCompleted({required Duration position, required bool viaFallback}) {
    final total = effectiveDuration;
    onPlaybackCompleted?.call(
      PlaybackCompleted(
        position: position,
        duration: total,
        viaFallback: viaFallback,
      ),
    );
  }

  /// 仅位置/缓冲变化时的轻量广播。
  ///
  /// mpv 的位置流高频发射（每秒数次），每次都重建完整的 controls 列表与
  /// processingState 开销可观。这里只更新位置/缓冲两个字段，其它沿用上一次
  /// 全量广播的结果。
  void _broadcastPositionOnly() {
    final prev = playbackState.value;
    if (prev.processingState == AudioProcessingState.idle) {
      // 没曲目时位置无意义，也避免给空闲态塞脏位置。
      return;
    }
    final state = _player.state;
    playbackState.add(
      prev.copyWith(
        updatePosition: state.position,
        bufferedPosition: state.buffer > state.position
            ? state.buffer
            : state.position,
      ),
    );
  }

  void _broadcastState() {
    final hasItem = mediaItem.value != null;
    final state = _player.state;
    playbackState.add(
      playbackState.value.copyWith(
        controls: [
          MediaControl.skipToPrevious,
          if (state.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          MediaControl.stop,
        ],
        systemActions: const {MediaAction.seek},
        androidCompactActionIndices: const [0, 1, 2],
        // 暂停不等于空闲：只有「没有曲目」才是 idle，暂停仍是 ready，
        // 否则系统的播放/暂停状态会来回跳变。
        processingState: !hasItem
            ? AudioProcessingState.idle
            : state.completed
            ? AudioProcessingState.completed
            : state.buffering
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
        playing: state.playing,
        updatePosition: state.position,
        // 缓冲进度用 mpv 自报的缓冲位置，不再拿总时长冒充。
        bufferedPosition: state.buffer > state.position
            ? state.buffer
            : state.position,
        speed: state.rate,
        queueIndex: _queueIndex,
      ),
    );
  }

  /// 收到播放完成事件（用于自动下一首）。保留旧接口以兼容调用点。
  ///
  /// 新代码应直接用 [onPlaybackCompleted]：它会带上完成事实快照，
  /// 便于区分「正常播完」与「流被截断」。
  void onCompleted(void Function() callback) =>
      onPlaybackCompleted = (_) => callback();

  /// 上限：目前直接用原始 String 流，保留给上层按需去抖。

  /// 播放网络地址。[headers] 会原样带给底层（Referer/UA 防盗链）。
  ///
  /// [meta] 非空时同步更新通知栏的 MediaItem 信息。
  /// [start] / [end] 用于 CUE 分轨：把播放区间交给 mpv 的 `start` / `end`
  /// 属性（换曲卸载时 media_kit 会自行重置为 `none`，不会串到下一首）。
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) async {
    if (meta != null) {
      // 记住原始元信息：控制中心歌词联动时需要还原「歌名 - 歌手」文本。
      _baseMeta = meta;
      _lockScreenLyric = null;
      mediaItem.add(
        MediaItem(
          id: meta.id,
          title: meta.title,
          artist: meta.artist,
          album: meta.album,
          artUri: meta.artUri,
          duration: meta.duration,
        ),
      );
      _broadcastState();
    }
    try {
      _userPaused = false;
      _interrupted = false;
      // 换曲：复位进度闸门与「提前结束」判定所依赖的快照。
      _progressGate.beginTrack();
      _lastProgressPosition = Duration.zero;
      _engineReportedCompleted = false;
      // 新曲尚未证明能播：要等位置真的推进才算「放出来了」。
      _hasAdvanced = false;
      // 播放前申请音频焦点（同时把 AudioAttributes 落成 music）。
      await _requestFocus();
      await _player.open(
        Media(url, httpHeaders: headers, start: start, end: end),
        play: true,
      );
      // 打开成功后才标记「已加载」，避免失败时被误判为可直接续播。
      _loadedId = meta?.id;
      // 引擎里已有真实媒体：恢复进度不再需要兜底。
      clearResumeState();
      // 时长事件可能早于 _loadedId 就位（被上面那道闸挡掉了），这里补一次：
      // 系统媒体控制的时间轴端点依赖 MediaItem.duration，缺了进度条就拖不动。
      _syncMediaItemDuration();
    } catch (e) {
      _loadedId = null;
      AppLogger.instance.error(
        LogModule.playback,
        '引擎打开媒体失败',
        fields: {'kind': describeError(e), 'url': elide(url, max: 100)},
        exception: e,
      );
      rethrow;
    }
  }

  /// 当前已实际加载到引擎的曲目 id（用于判断能否直接 play/pause）。
  String? _loadedId;
  String? get loadedId => _loadedId;

  /// 引擎里是否已加载了 [id] 这一首（决定「播放」是续播还是重新解析）。
  ///
  /// 不再用「时长 > 0」判断：网络流刚打开时时长可能还是 0，会被误判为未加载
  /// 而触发整首重新解析。
  bool hasLoaded(String? id) => id != null && id.isNotEmpty && id == _loadedId;

  /// 是否由用户主动暂停（用于区分「用户暂停」与「播放卡死」）。
  bool _userPaused = false;
  bool get userPaused => _userPaused;

  /// 当前暂停是否由系统打断（来电、其它 App 抢占焦点）造成。
  ///
  /// 只有它和 `_userPaused` 同时为假时才在打断结束后自动续播：
  /// - 打断暂停 → 打断结束：续播（用户没动过手，打断是暂时的）；
  /// - 用户暂停 → 打断 → 打断结束：保持暂停（用户的选择优先）。
  ///
  /// 用户任何主动操作（play / pause / stop / 换曲）都会清掉它。
  bool _interrupted = false;

  /// 更新队列位置（通知栏「上一首/下一首」高亮用）。
  void updateQueueIndex(int index) {
    _queueIndex = index;
    _broadcastState();
  }

  /// 当前曲目的原始元信息（控制中心歌词联动时用于还原文本）。
  MediaMeta? _baseMeta;

  /// 最近一次写入控制中心的歌词行（用于去重，避免重复 add 造成抖动）。
  String? _lockScreenLyric;

  /// 控制中心 / 锁屏媒体卡的歌词联动。
  ///
  /// [mode] 为 off 时恢复原始「歌名 / 歌手」；[title] 把歌词放歌名位置、
  /// 歌手位置显示「歌名 - 歌手」；[artist] 反之。歌词行未变化时不更新。
  /// 仅 iOS 有实际效果（Android 通知栏布局由系统决定）。
  /// 把 mpv 解析出的真实时长补回 [mediaItem]。
  ///
  /// 系统媒体控制（Windows SMTC、Android 通知、iOS 锁屏）的时间轴端点
  /// 只认 `MediaItem.duration`，不看播放器内部的 `effectiveDuration`。
  /// 网络流的插件元数据经常不带时长（`Track.duration` 为空），此时
  /// `MediaItem.duration` 是 null，系统收到的 `EndTime` 就是 0——表现
  /// 为**媒体卡片上的进度条可见但拖不动**，因为可拖范围是 [0, 0]。
  ///
  /// 只在时长确实变化时重发，避免每次 duration 事件都重建 MediaItem
  /// （部分流会反复发射同一值）。
  ///
  /// 只认引擎自报的时长，**不**走 [effectiveDuration] 的 `_resumeDuration`
  /// 兜底：那个值是「重启后还没播放」时给 UI 用的旧曲目时长，把它写进
  /// 新曲目的 MediaItem 会让系统时间轴显示上一首的长度。
  ///
  /// 另外要求 `_loadedId` 与当前 MediaItem 对应：换曲瞬间引擎里可能还
  /// 残留上一首的时长，此时新曲目的 MediaItem 已经就位，不设这道闸就会
  /// 把旧时长钉到新曲目上（时间轴端点错、进度条比例全错）。
  void _syncMediaItemDuration() {
    final current = mediaItem.value;
    if (current == null) return;
    final total = _player.state.duration;
    if (!MediaItemDurationSync.shouldApply(
      engineDuration: total,
      currentDuration: current.duration,
      loadedId: _loadedId,
      mediaItemId: current.id,
    )) {
      return;
    }
    mediaItem.add(current.copyWith(duration: total));
  }

  void applyLockScreenLyric(LockScreenLyricMode mode, String? lyric) {
    final base = _baseMeta;
    if (base == null) return;
    final artistLabel = base.artist.isEmpty
        ? base.title
        : '${base.title} - ${base.artist}';

    final String title;
    final String artist;
    final String? newLyric;
    switch (mode) {
      case LockScreenLyricMode.off:
        title = base.title;
        artist = base.artist;
        newLyric = null;
      case LockScreenLyricMode.title:
        title = (lyric == null || lyric.trim().isEmpty)
            ? base.title
            : lyric.trim();
        artist = artistLabel;
        newLyric = title;
      case LockScreenLyricMode.artist:
        title = artistLabel;
        artist = (lyric == null || lyric.trim().isEmpty)
            ? base.artist
            : lyric.trim();
        newLyric = artist;
    }
    // 歌词与模式都没变化时跳过，避免高频位置回调反复重建 MediaItem。
    if (newLyric == _lockScreenLyric &&
        mediaItem.value?.title == title &&
        mediaItem.value?.artist == artist) {
      return;
    }
    _lockScreenLyric = newLyric;
    final current = mediaItem.value;
    if (current == null) return;
    mediaItem.add(
      current.copyWith(title: title, artist: artist, album: base.album),
    );
  }

  @override
  Future<void> play() async {
    _userPaused = false;
    _interrupted = false;
    await _requestFocus();
    await _player.play();
  }

  @override
  Future<void> pause() async {
    _userPaused = true;
    _interrupted = false;
    await _player.pause();
    await _abandonFocus();
  }

  @override
  Future<void> stop() async {
    await _player.stop();
    // 停止后引擎里不再有可用媒体，清掉标记，下次播放会重新解析。
    _loadedId = null;
    _userPaused = false;
    _interrupted = false;
    await _abandonFocus();
    mediaItem.add(null);
    await super.stop();
    _broadcastState();
  }

  @override
  Future<void> seek(Duration position) async {
    // seek 目标较大时（刷新链接后续播、用户拖到中后段），装载/定位期间
    // 位置可能短暂回落到目标之前。开启抑制，避免 UI 闪回。
    _progressGate.expectSeekTo(position);
    // seek 后位置可能前跳，兜底判定不能沿用旧的位置缓存。
    if (position > _lastProgressPosition) _lastProgressPosition = position;
    await _player.seek(position);
  }

  /// 记录「上层即将 seek 到 [target]」，在真正 seek 之前就抑制假回退。
  ///
  /// 刷新链接的场景是：先 open（位置归零）→ 再 seek 回原位置。中间那段
  /// 零位置采样会外发，必须提前拦。上层在 `open` 之后、`seek` 之前调用。
  void expectSeekTo(Duration target) => _progressGate.expectSeekTo(target);

  /// 解除回退抑制（上层决定不再续播时调用）。
  void clearSeekExpectation() => _progressGate.clearRewindSuppression();

  /// 等到「链路确实已经流出数据」再返回。
  ///
  /// 冷启动续播要先 seek 回上次的位置，而 seek 会向本地代理发**带 Range 的
  /// 请求**；代理那一段必须等上游响应头才知道真实总长度、才能回 206，冷启动
  /// 时上游还要做 TLS 握手，这一等就是一两秒。此时 mpv 刚 open 完、连接还没
  /// 走顺，等不到这条 Range 响应就报 `Failed to open`——表现为「只有冷启动
  /// 接着上次那首歌播才会失败，正常从头播没事」（从头播是 `bytes=0-`，
  /// 代理不转发 Range，可以边转边存）。
  ///
  /// 判据用 [buffered] > 0 而不是 `buffering == false`：后者受 `cache-secs`
  /// 影响，要等缓存攒够 30 秒才翻转，太晚。
  Future<bool> waitUntilReady({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (buffered > Duration.zero || position > Duration.zero) return true;
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      // 用户中途暂停/切歌时不必再等：上层会用代次守卫丢掉结果。
      if (buffered > Duration.zero || position > Duration.zero) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  @override
  Future<void> skipToNext() async {
    _onSkip?.call(true);
  }

  @override
  Future<void> skipToPrevious() async {
    _onSkip?.call(false);
  }

  /// 系统「上一首/下一首」回调，由上层接到队列切歌逻辑。
  void Function(bool next)? _onSkip;
  set skipCallback(void Function(bool next) cb) => _onSkip = cb;

  Future<void> setVolume(double volume) {
    // 用户主动调音量：作废 duck 记录，避免打断结束时把用户的新音量顶回去。
    _duck.onUserVolumeChange();
    return _player.setVolume(volume);
  }

  /// 静音/取消静音（记住上一次的可听音量）。
  Future<void> toggleMute() async {
    // 用户主动静音：作废 duck 记录，避免打断结束把静音顶回有声。
    _duck.onUserVolumeChange();
    final current = _player.state.volume;
    if (current > 0) {
      _lastAudibleVolume = current;
      await _player.setVolume(0);
    } else {
      await _player.setVolume(
        _lastAudibleVolume > 0 ? _lastAudibleVolume : 100,
      );
    }
  }

  double _lastAudibleVolume = 100;

  bool get muted => _player.state.volume <= 0;

  /// 倍速的合法范围。
  ///
  /// 下界 0.1、上界 5.0 与播放页的倍速面板一致。mpv 本身只要求 `rate > 0`
  /// （media_kit `setRate` 对 `<= 0` 抛 ArgumentError），这里收窄到这个区间
  /// 只是为了和 UI 对齐：滑块能拨到的范围就是引擎真正会接受的范围。
  static const double minSpeed = 0.1;
  static const double maxSpeed = 5.0;

  /// 播放速度（1.0 为原速）；同步到通知栏的 playbackState。
  @override
  Future<void> setSpeed(double speed) async {
    final clamped = speed.clamp(minSpeed, maxSpeed);
    await _player.setRate(clamped);
    _speedCtrl.add(clamped);
    playbackState.add(playbackState.value.copyWith(speed: clamped));
  }

  double get speed => _player.state.rate;

  Future<void> dispose() async {
    await _completedSub?.cancel();
    await _interruptSub?.cancel();
    await _noisySub?.cancel();
    await _abandonFocus();
    for (final s in _subs) {
      await s.cancel();
    }
    await _positionCtrl.close();
    await _durationCtrl.close();
    await _speedCtrl.close();
    await _player.dispose();
  }
}

/// 一次「播放完成」的事实快照。
///
/// 引擎报 `completed` 与位置兜底两条路径都会产出它。上层用它区分：
///
/// - **正常播完**：已播位置接近总时长；
/// - **流被截断**：CDN 提前关闭连接时 mpv 也会认为 EOF 到达
///   （`eof-reached`），此时已播位置远小于总时长。这种「完成」不该当作
///   播完去跳下一首，而应交给失败恢复去换链重试。
class PlaybackCompleted {
  const PlaybackCompleted({
    required this.position,
    required this.duration,
    this.viaFallback = false,
  });

  /// 本次完成时的有效播放位置。
  ///
  /// 事件路径取「最后一次推进中的位置」——mpv 在 completed 时的实时
  /// `time-pos` 可能已被清零，直接读会得到 0，从而把正常播完误判为截断。
  final Duration position;

  /// 引擎（或元信息兜底）给出的总时长；未知时为 0。
  final Duration duration;

  /// 是否由位置兜底触发（引擎的 completed 事件没有到达）。
  final bool viaFallback;

  /// 已播比例；时长未知时返回 null（调用方应视为「无法判断」）。
  double? get playedRatio {
    if (duration <= Duration.zero) return null;
    final ratio = position.inMilliseconds / duration.inMilliseconds;
    if (ratio.isNaN || ratio.isInfinite) return null;
    return ratio.clamp(0.0, 1.0);
  }

  /// 是否应当视为「提前结束」（流被截断）而非正常播完。
  ///
  /// 时长未知时一律当作正常播完——没有依据就不要拦，误伤正常播放的
  /// 代价比漏判更高（与 [docs/pitfalls.md] §15 的取舍一致）。
  bool get looksTruncated {
    final ratio = playedRatio;
    return ratio != null && ratio < kTruncatedPlayRatio;
  }
}

/// 低于该已播比例即视为「流被截断」而非正常播完。
const double kTruncatedPlayRatio = 0.8;

/// 轻量元信息，避免播放层依赖 UI 数据结构。
class MediaMeta {
  const MediaMeta({
    required this.id,
    required this.title,
    this.artist = '',
    this.album = '',
    this.artUri,
    this.duration,
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final Uri? artUri;
  final Duration? duration;
}
