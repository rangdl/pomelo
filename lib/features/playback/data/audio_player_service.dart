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
import '../domain/playback_completed.dart';
import '../domain/playback_output.dart';
import '../domain/playback_ports.dart';
import '../domain/playback_target.dart';
import '../domain/playback_progress_gate.dart';
import 'duck_volume_controller.dart';
import 'equalizer_backend.dart';

// 模型已下沉到 domain 层；这里重新导出，既有调用方的 import 路径保持不变。
export '../domain/playback_completed.dart'
    show PlaybackCompleted, kTruncatedPlayRatio;
export '../domain/playback_target.dart' show MediaMeta;

part 'engine/audio_focus_controller.dart';
part 'engine/engine_setup.dart';
part 'engine/playback_controls.dart';
part 'engine/playback_gate_controller.dart';
part 'engine/resume_state.dart';
part 'engine/stream_helpers.dart';
part 'engine/system_media_bridge.dart';

/// 基于 media_kit + audio_service 的播放器封装。
///
/// 同时承担两个角色：
///   - 对 UI：暴露位置/时长/播放态/错误等流与基础控制；
///   - 对系统：作为 [AudioHandler] 提供通知栏 / 锁屏 / 蓝牙耳机
///     的媒体控制（播放、暂停、上一首、下一首、进度拖动）。
///
/// 解码引擎仍是 media_kit 的 libmpv；audio_service 只负责把控制下沉到前台
/// Service 与 MediaSession，让切后台 / 锁屏后音乐继续播放并可被系统控制。
///
/// 具体实现按职责拆在同 library 的 `part` 文件里（`engine/`）：
/// 引擎初始化与 mpv 诊断、音频焦点/打断、系统媒体桥接、恢复进度兜底、
/// 进度闸门与完成判定、播放控制。
class AudioPlayerService extends BaseAudioHandler
    with SeekHandler
    implements PlaybackHost, PlaybackOutput {
  AudioPlayerService() : _player = _createMpvPlayer() {
    _wireWindowsMediaControls();
    _tuneNetwork();
    _wireStreams();
    _setupAudioSession();
    _wireMpvDiagnostics();
  }

  final Player _player;

  /// 均衡器后端（懒创建，首次使用时才探测）。
  EqualizerBackend? _equalizerBackend;

  /// 取得均衡器后端。同一个播放器实例只创建一个。
  EqualizerBackend get equalizerBackend =>
      _equalizerBackend ??= MpvEqualizerBackend(_player);

  /// 音频会话：负责申请/释放音频焦点，并把 AudioAttributes 标记为音乐类型。
  ///
  /// 华为等 OEM 的「控制中心媒体卡」会据此判断是否为正在播放的音乐 App；
  /// 不申请焦点时 content type 会是 UNKNOWN，卡片可能只显示「未在播放」。
  AudioSession? _session;
  StreamSubscription<AudioInterruptionEvent>? _interruptSub;
  StreamSubscription<void>? _noisySub;

  /// 系统 duck（闪避，如导航播报）的音量状态机。
  final _duck = DuckVolumeController();

  /// 恢复的进度：应用重启后引擎里没有媒体，position 恒为 0。
  ///
  /// 记录上次退出时的位置与对应曲目，UI 与歌词在没有真实媒体前以此为起点，
  /// 首次真正播放这首歌时由上层 seek 回这里。
  Duration _resumePosition = Duration.zero;
  String? _resumeItemId;
  Duration? _resumeDuration;

  /// 设置恢复状态（启动时由快照注入）。
  void setResumeState(String id, Duration position, {Duration? duration}) =>
      _setResumeState(id, position, duration: duration);

  /// 该曲目是否需要从恢复进度续播；不需要时返回 null。
  @override
  Duration? resumePositionFor(String id) => _resumePositionFor(id);

  /// 清空恢复进度（已经真正 seek 过之后调用）。
  @override
  void clearResumeState() => _clearResumeState();

  /// UI 看到的位置：引擎里没有加载媒体时用恢复进度兜底。
  Duration get displayPosition => _displayPosition;

  // 供 UI 直接消费的细粒度流（与 audio_service 的 playbackState 并行存在）。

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

  @override
  Stream<Duration> get positionStream => _positionStream;
  late final Stream<Duration> _positionStream = _withCurrent(
    _positionCtrl.stream,
    () => displayPosition,
  );

  @override
  Stream<Duration> get durationStream => _durationStream;
  late final Stream<Duration> _durationStream = _withCurrent(
    _durationCtrl.stream,
    () => effectiveDuration,
  );
  @override
  Stream<bool> get playingStream => _player.stream.playing;
  @override
  Stream<bool> get bufferingStream => _player.stream.buffering;
  Stream<bool> get completedStream => _player.stream.completed;
  @override
  Stream<double> get volumeStream => _player.stream.volume;

  /// 播放速度流（倍速面板用）。
  ///
  /// 不直接暴露 mpv 的 rate 流：`setSpeed` 会把范围夹到 [minSpeed]–[maxSpeed]，
  /// UI 侧拿到的必须是夹过之后的值，否则滑块与实际速率对不上。
  @override
  Stream<double> get speedStream => _speedCtrl.stream;
  final StreamController<double> _speedCtrl =
      StreamController<double>.broadcast();

  /// 有效时长流；注意部分流 mpv 不再发射 duration 事件，UI 侧应把
  /// [effectiveDuration] 作为 StreamBuilder 的 initialData。
  @override
  Stream<Duration> get effectiveDurationStream => _durationStream;

  /// 有效时长：优先用引擎（mpv）解析出的真实时长；拿不到时（部分网络流
  /// 解析不出容器时长，会一直是 0）退回媒体元信息里带的时长，保证进度条
  /// 可拖动、总时长有显示。
  @override
  Duration get effectiveDuration => _effectiveDuration;

  @override
  Duration get position => _player.state.position;
  @override
  Duration get duration => _player.state.duration;

  /// 引擎是否正在缓冲（mpv 的真实状态，非人为标记）。
  ///
  /// 播放按钮据此显示环形进度：取链中、以及 open 之后等首帧，mpv 都会报
  /// buffering=true，出声后自动转 false。不需要上层再自己维护一个「加载中」。
  @override
  bool get buffering => _player.state.buffering;

  /// mpv 已缓存到的位置。>0 说明链路真的通了、拿到并写进了数据。
  Duration get buffered => _player.state.buffer;
  @override
  bool get playing => _player.state.playing;
  @override
  double get volume => _player.state.volume;
  @override
  bool get muted => _player.state.volume <= 0;
  @override
  double get speed => _player.state.rate;

  @override
  bool get isRemote => false;

  @override
  String? get remoteName => null;

  /// 引擎倍速范围，与播放页倍速面板一致。
  static const double minSpeed = 0.1;
  static const double maxSpeed = 5.0;

  dynamic _completedSub;
  final List<StreamSubscription> _subs = [];

  /// 当前曲目在队列中的位置（由上层通过 [updateQueueIndex] 同步）。
  int _queueIndex = 0;

  /// 播放进度闸门：位置兜底触发完成 + 装载期回退抑制。
  final PlaybackProgressGate _progressGate = PlaybackProgressGate();

  /// 最后一次有效的位置采样（仅在真正播放时更新）。
  Duration _lastProgressPosition = Duration.zero;
  bool _engineReportedCompleted = false;

  /// 播放完成事件流（与 [onPlaybackCompleted] 回调并行，供 [PlaybackTarget] 消费）。
  @override
  Stream<PlaybackCompleted> get playbackCompletedStream =>
      _completedCtrl.stream;
  final StreamController<PlaybackCompleted> _completedCtrl =
      StreamController<PlaybackCompleted>.broadcast();

  /// 本曲位置首次推进到非零时发一次（供 [PlaybackTarget] 消费）。
  @override
  Stream<void> get advancedStream => _advancedCtrl.stream;
  final StreamController<void> _advancedCtrl =
      StreamController<void>.broadcast();

  /// 播放完成回调（上层据此按播放模式自动切歌）。
  void Function(PlaybackCompleted event)? onPlaybackCompleted;

  /// 本曲位置是否已经推进过（每曲只报一次「真的播出来了」）。
  bool _hasAdvanced = false;

  /// 本曲确实出声了：位置推进到了非零值。
  void Function()? onPlaybackAdvanced;

  /// 即将执行播放（含通知栏/锁屏/媒体键与打断恢复）前调用。
  ///
  /// 长时间后台后代理条目可能已过期；系统媒体控制直接走 `play()` 不经过
  /// 编排层的 `togglePlay()`，需要这个同步回调刷新代理登记。
  void Function()? onBeforePlay;

  /// 系统媒体控制（通知栏 / 锁屏 / 媒体键）触发播放/暂停前调用。
  ///
  /// 返回 true 表示已由远端投送目标处理，跳过本地引擎；未投送时返回
  /// false，本地引擎照常执行。
  Future<bool> Function(bool play)? onTransportCommand;

  /// 收到播放完成事件（用于自动下一首）。保留旧接口以兼容调用点。
  void onCompleted(void Function() callback) =>
      onPlaybackCompleted = (_) => callback();

  /// 当前已实际加载到引擎的曲目 id（用于判断能否直接 play/pause）。
  String? _loadedId;
  @override
  String? get loadedId => _loadedId;

  /// 引擎里是否已加载了 [id] 这一首（决定「播放」是续播还是重新解析）。
  @override
  bool hasLoaded(String? id) => id != null && id.isNotEmpty && id == _loadedId;

  /// 是否由用户主动暂停（用于区分「用户暂停」与「播放卡死」）。
  bool _userPaused = false;
  @override
  bool get userPaused => _userPaused;

  /// 当前暂停是否由系统打断（来电、其它 App 抢占焦点）造成。
  bool _interrupted = false;

  /// 更新队列位置（通知栏「上一首/下一首」高亮用）。
  @override
  void updateQueueIndex(int index) => _updateQueueIndex(index);

  /// 当前曲目的原始元信息（控制中心歌词联动时用于还原文本）。
  MediaMeta? _baseMeta;

  /// 最近一次写入控制中心的歌词行（用于去重）。
  String? _lockScreenLyric;

  /// 控制中心 / 锁屏媒体卡的歌词联动。
  void applyLockScreenLyric(LockScreenLyricMode mode, String? lyric) =>
      _applyLockScreenLyric(mode, lyric);

  /// 播放网络地址；[meta] 非空时同步通知栏 MediaItem，[start]/[end] 用于 CUE 分轨。
  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) => _openMedia(url, headers: headers, meta: meta, start: start, end: end);

  @override
  Future<void> play() async {
    final handler = onTransportCommand;
    if (handler != null && await handler(true)) return;
    await _play();
  }

  @override
  Future<void> pause() async {
    final handler = onTransportCommand;
    if (handler != null && await handler(false)) return;
    await _pause();
  }

  @override
  Future<void> stop() async {
    await _stopEngine();
    await super.stop();
    _broadcastState();
  }

  @override
  Future<void> seek(Duration position) => _seek(position);

  /// 记录「上层即将 seek 到 [target]」，在真正 seek 之前就抑制假回退。
  @override
  void expectSeekTo(Duration target) => _expectSeekTo(target);

  /// 解除回退抑制（上层决定不再续播时调用）。
  @override
  void clearSeekExpectation() => _clearSeekExpectation();

  /// 等到「链路确实已经流出数据」再返回。
  @override
  Future<bool> waitUntilReady({
    Duration timeout = const Duration(seconds: 8),
  }) => _waitUntilReady(timeout: timeout);

  @override
  Future<void> skipToNext() => _skipToNext();

  @override
  Future<void> skipToPrevious() => _skipToPrevious();

  /// 系统「上一首/下一首」回调，由上层接到队列切歌逻辑。
  void Function(bool next)? _onSkip;
  set skipCallback(void Function(bool next) cb) => _onSkip = cb;

  @override
  Future<void> setVolume(double volume) => _setVolume(volume);

  /// 静音/取消静音（记住上一次的可听音量）。
  @override
  Future<void> toggleMute() => _toggleMute();

  double _lastAudibleVolume = 100;

  /// 播放速度（1.0 为原速）；同步到通知栏的 playbackState。
  @override
  Future<void> setSpeed(double speed) => _setSpeed(speed);

  Future<void> dispose() => _disposePlayer();
}
