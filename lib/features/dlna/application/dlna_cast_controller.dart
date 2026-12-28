import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../playback/application/player_actions.dart';
import '../../playback/application/source_plan.dart';
import '../../playback/application/source_resolver.dart';
import '../../playback/data/playback_proxy_adapter.dart';
import '../../playback/domain/playback_completed.dart';
import '../../playback/domain/playback_ports.dart';
import '../../playback/domain/playback_target.dart';
import '../../playback/presentation/playback_providers.dart';
import '../domain/dlna_device.dart';
import '../domain/dlna_error.dart';
import 'dlna_renderer_target.dart';

/// 投送会话状态（供 UI 展示与控制）。
class DlnaCastState {
  const DlnaCastState({
    this.device,
    this.connecting = false,
    this.playing = false,
    this.buffering = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.volume,
    this.error,
    this.trackTitle,
  });

  /// 当前投送设备；null 表示未在投送。
  final DlnaDevice? device;

  /// 正在建立投送（打开 LAN 监听 / SetAVTransportURI）。
  final bool connecting;
  final bool playing;
  final bool buffering;
  final Duration position;
  final Duration duration;

  /// 渲染器音量（0-100）；设备不支持 RenderingControl 时为 null。
  final int? volume;

  /// 最近一次错误提示（中文）；无错误为 null。
  final String? error;

  /// 正在投送的曲目名。
  final String? trackTitle;

  /// 是否正在投送（已选定设备）。
  bool get casting => device != null;

  DlnaCastState copyWith({
    DlnaDevice? device,
    bool clearDevice = false,
    bool? connecting,
    bool? playing,
    bool? buffering,
    Duration? position,
    Duration? duration,
    int? volume,
    bool clearVolume = false,
    String? error,
    bool clearError = false,
    String? trackTitle,
    bool clearTrackTitle = false,
  }) {
    return DlnaCastState(
      device: clearDevice ? null : (device ?? this.device),
      connecting: connecting ?? this.connecting,
      playing: playing ?? this.playing,
      buffering: buffering ?? this.buffering,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      volume: clearVolume ? null : (volume ?? this.volume),
      error: clearError ? null : (error ?? this.error),
      trackTitle: clearTrackTitle ? null : (trackTitle ?? this.trackTitle),
    );
  }
}

/// DLNA 投送控制器：管理「选择设备 → 投送当前曲目 → 控制/状态同步 → 停止」。
///
/// 生产环境（[useOrchestrator] 为 true）把投送交给 [PlaybackOrchestrator]：
/// 由编排层负责目标生命周期、切歌与统一输出切换，本控制器只负责 LAN 监听
/// 生命周期、UI 状态同步与错误提示。单测可关闭编排层，由控制器直接持有
/// [DlnaRendererTarget] 验证协议行为。
///
/// 取链、缓存、边下边存仍由本地代理负责：投送前开启代理的 LAN 监听，
/// 通过 [SourcePlanner.buildLanMedia] 构造局域网可访问的地址。停止投送后
/// 关闭 LAN 监听，避免代理长期暴露在局域网。
class DlnaCastController extends Notifier<DlnaCastState> {
  DlnaCastController({
    this.proxy,
    this.targetFactory,
    this.useOrchestrator = true,
  });

  /// 可注入的本地代理端口（测试用）；null 时从 [mediaProxyServerProvider]
  /// 取代理实例（未注入时回退到全局实例以兼容现有调用方）。
  final PlaybackProxy? proxy;

  /// 可注入的渲染器目标构造器（测试用）。
  final DlnaRendererTarget Function(DlnaDevice device)? targetFactory;

  /// 是否通过播放编排层切换活动目标（生产环境为 true；单测可关闭）。
  final bool useOrchestrator;

  PlaybackTarget? _target;
  final List<StreamSubscription<Object?>> _subs = [];
  int _generation = 0;
  bool _disposed = false;

  /// 曲目播放完成回调（由编排层接到自动切歌；用户主动停止不触发）。
  void Function(PlaybackCompleted event)? onTrackCompleted;

  PlaybackProxy? get _proxy {
    final injected = proxy;
    if (injected != null) return injected;
    final server = ref.read(mediaProxyServerProvider);
    return server == null ? null : MediaProxyAdapter(server);
  }

  @override
  DlnaCastState build() {
    ref.onDispose(() {
      _disposed = true;
      unawaited(_teardown(disableLan: true));
    });
    return const DlnaCastState();
  }

  /// 把 [item] 投送到 [device]。已投送时切换设备/曲目会先停止旧目标。
  Future<bool> cast(Track item, DlnaDevice device) async {
    final generation = ++_generation;
    state = DlnaCastState(
      device: device,
      connecting: true,
      trackTitle: item.title,
    );
    await _teardown(disableLan: false);
    if (_disposed || generation != _generation) return false;

    final proxy = _proxy;
    if (proxy == null) {
      _fail(generation, '本地代理未启动，无法投送');
      return false;
    }
    final lanBase = await proxy.enableLan();
    if (lanBase == null) {
      _fail(generation, '没有可用的局域网地址，请确认已连接 Wi-Fi 或局域网');
      return false;
    }
    if (_disposed || generation != _generation) return false;

    final planner = SourcePlanner(
      SourceResolver(ref, linkCache: ref.read(mediaLinkStoreProvider)),
    );
    final media = planner.buildLanMedia(
      item,
      proxy: proxy,
      quality: ref.read(audioQualityProvider).musicFreeValue,
    );
    if (media == null) {
      await proxy.disableLan();
      _fail(generation, '无法构造局域网播放地址');
      return false;
    }

    if (useOrchestrator) {
      final ok = await ref
          .read(playerActionsProvider)
          .castToRemote(device.udn, item: item);
      if (_disposed || generation != _generation) {
        if (ok) unawaited(_stopOrchestratorCast());
        return false;
      }
      if (!ok) {
        await proxy.disableLan();
        _fail(generation, '投送失败：设备未响应或无法播放');
        return false;
      }
      final remote = ref.read(playerActionsProvider).orchestrator.remoteTarget;
      if (remote == null) {
        await proxy.disableLan();
        _fail(generation, '投送失败：远端目标未建立');
        return false;
      }
      _target = remote;
      _wireTarget(remote);
      state = state.copyWith(
        connecting: false,
        playing: remote.playing,
        buffering: true,
        duration: media.duration ?? Duration.zero,
        clearError: true,
      );
      AppLogger.instance.info(
        LogModule.playback,
        '开始 DLNA 投送',
        fields: {
          'device': device.friendlyName,
          'udn': device.udn,
          'title': item.title,
        },
      );
      unawaited(_refreshVolume(remote));
      return true;
    }

    DlnaRendererTarget? target;
    try {
      target =
          targetFactory?.call(device) ?? DlnaRendererTarget(device: device);
      _target = target;
      _wireTarget(target);
      await target.open(media);
      if (_disposed || generation != _generation) return false;
      state = state.copyWith(
        connecting: false,
        playing: true,
        buffering: true,
        duration: media.duration ?? Duration.zero,
        clearError: true,
      );
      AppLogger.instance.info(
        LogModule.playback,
        '开始 DLNA 投送',
        fields: {
          'device': device.friendlyName,
          'udn': device.udn,
          'title': item.title,
        },
      );
      unawaited(_refreshVolume(target));
      return true;
    } catch (e) {
      if (_disposed || generation != _generation) return false;
      await _teardown(disableLan: true);
      _fail(generation, '投送失败：${_describeError(e)}');
      return false;
    }
  }

  /// 暂停/继续投送。
  Future<void> togglePlayPause() async {
    final target = _target;
    if (target == null) return;
    try {
      if (state.playing) {
        await target.pause();
        state = state.copyWith(playing: false);
      } else {
        await target.play();
        state = state.copyWith(playing: true);
      }
    } catch (e) {
      _setError('控制失败：${_describeError(e)}');
    }
  }

  /// Seek 到指定位置。
  Future<void> seek(Duration position) async {
    final target = _target;
    if (target == null) return;
    try {
      await target.seek(position);
      state = state.copyWith(position: position);
    } catch (e) {
      _setError('定位失败：${_describeError(e)}');
    }
  }

  /// 设置渲染器音量（0-100）。
  Future<void> setVolume(double volume) async {
    final target = _target;
    if (target == null) return;
    final value = volume.round().clamp(0, 100).toInt();
    try {
      await target.setVolume(value.toDouble());
      state = state.copyWith(volume: value);
    } catch (e) {
      _setError('调节音量失败：${_describeError(e)}');
    }
  }

  /// 停止投送并关闭 LAN 监听。
  Future<void> stop() async {
    _generation++;
    if (useOrchestrator) {
      await _stopOrchestratorCast();
    }
    await _teardown(disableLan: true);
    if (_disposed) return;
    state = const DlnaCastState();
    AppLogger.instance.info(LogModule.playback, '已停止 DLNA 投送');
  }

  Future<void> _stopOrchestratorCast() async {
    try {
      await ref.read(playerActionsProvider).stopRemoteCast();
    } catch (_) {
      // 编排层未初始化（例如无播放器环境）时忽略，清理仍继续。
    }
  }

  // ---------------------------------------------------------------------------
  // 内部：目标接线 / 清理
  // ---------------------------------------------------------------------------

  void _wireTarget(PlaybackTarget target) {
    _subs.add(
      target.positionStream.listen((value) {
        if (!_disposed && identical(_target, target)) {
          state = state.copyWith(position: value);
        }
      }),
    );
    _subs.add(
      target.durationStream.listen((value) {
        if (!_disposed && identical(_target, target) && value > Duration.zero) {
          state = state.copyWith(duration: value);
        }
      }),
    );
    _subs.add(
      target.playingStream.listen((value) {
        if (!_disposed && identical(_target, target)) {
          state = state.copyWith(playing: value);
        }
      }),
    );
    _subs.add(
      target.bufferingStream.listen((value) {
        if (!_disposed && identical(_target, target)) {
          state = state.copyWith(buffering: value);
        }
      }),
    );
    // 编排模式下完成事件由编排器统一接自动切歌，这里不再重复监听，
    // 避免同一首播完触发两次 skip。
    if (!useOrchestrator) {
      _subs.add(
        target.completedStream.listen((event) {
          if (!_disposed && identical(_target, target)) {
            onTrackCompleted?.call(event);
          }
        }),
      );
    }
  }

  Future<void> _refreshVolume(PlaybackTarget target) async {
    if (target is! RemoteVolumeControl) return;
    try {
      final volume = await (target as RemoteVolumeControl).readVolume();
      if (_disposed || !identical(_target, target)) return;
      state = state.copyWith(volume: volume);
    } catch (_) {
      // 不支持音量查询的设备忽略即可。
    }
  }

  Future<void> _teardown({required bool disableLan}) async {
    final subs = List<StreamSubscription<Object?>>.of(_subs);
    _subs.clear();
    for (final sub in subs) {
      await sub.cancel();
    }
    final target = _target;
    _target = null;
    // 编排层模式下目标由编排层持有并负责释放，这里只停自己的订阅。
    if (target != null && !useOrchestrator) {
      try {
        await target.stop();
      } catch (_) {
        // 设备可能已离线，停止失败不阻塞清理。
      }
      try {
        await target.dispose();
      } catch (_) {
        // 释放失败忽略。
      }
    }
    if (disableLan) {
      final proxy = _proxy;
      if (proxy != null && proxy.lanListening) {
        await proxy.disableLan();
      }
    }
  }

  void _fail(int generation, String message) {
    if (_disposed || generation != _generation) return;
    state = const DlnaCastState().copyWith(error: message);
  }

  void _setError(String message) {
    if (_disposed) return;
    state = state.copyWith(error: message);
    AppLogger.instance.warn(LogModule.playback, message);
  }

  static String _describeError(Object e) {
    if (e is DlnaUpnpException) return e.userMessage;
    if (e is DlnaException) return e.message;
    final text = e.toString();
    return text.startsWith('Exception: ') ? text.substring(11) : text;
  }
}

/// 全局 DLNA 投送控制器 provider。
final dlnaCastProvider = NotifierProvider<DlnaCastController, DlnaCastState>(
  DlnaCastController.new,
);
