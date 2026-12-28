/// 播放目标抽象：本地引擎与 DLNA 渲染器共用同一套接口。
///
/// 队列、切歌、播放模式留在应用层（`PlaybackOrchestrator`），目标只负责
/// 「打开一条媒体、控制播放、报告状态」。
library;

import 'playback_completed.dart';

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

/// 交给播放目标的一次播放请求：代理地址（或直连地址）+ 元信息。
class PlaybackMedia {
  const PlaybackMedia({
    required this.id,
    required this.url,
    required this.title,
    this.artist = '',
    this.album = '',
    this.artUri,
    this.duration,
    this.headers,
    this.start,
    this.end,
  });

  final String id;
  final String url;
  final String title;
  final String artist;
  final String album;
  final Uri? artUri;
  final Duration? duration;

  /// 直连回退路径的防盗链请求头；走本地代理时为 null。
  final Map<String, String>? headers;

  /// CUE 分轨区间。
  final Duration? start;
  final Duration? end;

  /// 转成引擎元信息。
  MediaMeta toMeta() => MediaMeta(
    id: id,
    title: title,
    artist: artist,
    album: album,
    artUri: artUri,
    duration: duration,
  );
}

/// 本地播放引擎的最小接口（`AudioPlayerService` 实现它）。
///
/// 抽出来是为了让 [LocalEngineTarget] 可注入假引擎做单测，而不必启动 mpv。
abstract interface class LocalPlaybackEngine {
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<PlaybackCompleted> get playbackCompletedStream;
  Stream<void> get advancedStream;

  bool get playing;
  bool get buffering;
  Duration get position;
  Duration get duration;

  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  });
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
}

/// 播放目标：本地引擎（mpv）或远端 DLNA 渲染器。
///
/// 约定：
/// - [open] 只负责把媒体交给目标并开始播放，不等待取链、不做「确认加载」；
/// - [positionStream] / [durationStream] / [playingStream] / [bufferingStream]
///   是目标当前状态的标准出口；
/// - [completedStream] 只在目标认为本曲播放完成（含位置兜底）时发事件；
/// - [advancedStream] 在位置首次从 0 推进到非零时发一次事件（仅用于 UI
///   状态与播放统计，不参与取链成败计数——取链成败完全在代理层）。
abstract interface class PlaybackTarget {
  /// 目标标识：`local` 或渲染器的 UDN。
  String get targetId;

  /// 面向用户的名称。
  String get displayName;

  /// 是否为远端渲染器（DLNA）。
  bool get isRemote;

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<PlaybackCompleted> get completedStream;

  /// 位置首次从 0 推进到非零时发一次。
  Stream<void> get advancedStream;

  bool get playing;
  bool get buffering;
  Duration get position;
  Duration get duration;

  /// 打开媒体并开始播放。
  Future<void> open(PlaybackMedia media);
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);

  /// 音量 0-100（与本地引擎音量量纲一致）。
  Future<void> setVolume(double volume);

  /// 释放目标自身持有的流/订阅；不负责释放共享的底层引擎实例。
  Future<void> dispose();
}

/// 远端渲染器可选的音量读取/静音能力。
abstract interface class RemoteVolumeControl {
  /// 读取渲染器当前音量（0-100）；设备不支持时返回 null。
  Future<int?> readVolume();

  /// 设置静音；设备不支持时返回 false。
  Future<bool> setMute(bool mute);
}
