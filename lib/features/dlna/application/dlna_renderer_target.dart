import 'dart:async';
import 'dart:io';

import '../../../shared/logging/app_logger.dart';
import '../../playback/domain/playback_completed.dart';
import '../../playback/domain/playback_target.dart';
import '../data/av_transport_client.dart';
import '../data/dlna_network.dart';
import '../data/gena_client.dart';
import '../data/rendering_control_client.dart';
import '../domain/didl_lite.dart';
import '../domain/dlna_device.dart';

/// DLNA 渲染器播放目标：把局域网 MediaRenderer 适配成统一的 [PlaybackTarget]。
///
/// - [open]：`SetAVTransportURI`（带 DIDL-Lite 元数据）+ `Play`；
/// - 状态同步：优先订阅 GENA `LastChange` 事件，失败或设备不支持时退化为
///   定时轮询 `GetTransportInfo` / `GetPositionInfo`；
/// - 完成判定：设备从播放中转为 `STOPPED` 时发出 [PlaybackCompleted]
///   （用户主动 [stop] 不发出）；
/// - 位置首次从 0 推进到非零时发出一次 [advancedStream]，仅用于 UI 与统计。
class DlnaRendererTarget implements PlaybackTarget, RemoteVolumeControl {
  DlnaRendererTarget({
    required DlnaDevice device,
    AvTransportClient? avTransport,
    RenderingControlClient? renderingControl,
    GenaClient? genaClient,
    this.pollInterval = const Duration(seconds: 1),
    this.enableGena = true,
    Future<InternetAddress?> Function()? localAddressResolver,
  }) : _device = device,
       _avTransport =
           avTransport ??
           _requireService(
             device.avTransport,
             'AVTransport',
             (service) => AvTransportClient(service: service),
           ),
       _renderingControl =
           renderingControl ??
           (device.renderingControl == null
               ? null
               : RenderingControlClient(service: device.renderingControl!)),
       _gena = genaClient,
       _localAddressResolver =
           localAddressResolver ?? (() => pickLocalLanAddress()) {
    if (avTransport == null && device.avTransport == null) {
      throw StateError('DLNA 设备 ${device.friendlyName} 缺少 AVTransport 服务');
    }
  }

  static T _requireService<T>(
    DlnaService? service,
    String name,
    T Function(DlnaService service) build,
  ) {
    if (service == null) {
      throw StateError('DLNA 设备缺少 $name 服务');
    }
    return build(service);
  }

  final DlnaDevice _device;
  final AvTransportClient _avTransport;
  final RenderingControlClient? _renderingControl;
  GenaClient? _gena;
  final Duration pollInterval;

  /// 是否尝试 GENA 事件订阅；false 时只轮询（测试/降级用）。
  final bool enableGena;

  final Future<InternetAddress?> Function() _localAddressResolver;

  final StreamController<Duration> _positionCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<Duration> _durationCtrl =
      StreamController<Duration>.broadcast();
  final StreamController<bool> _playingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<bool> _bufferingCtrl =
      StreamController<bool>.broadcast();
  final StreamController<PlaybackCompleted> _completedCtrl =
      StreamController<PlaybackCompleted>.broadcast();
  final StreamController<void> _advancedCtrl =
      StreamController<void>.broadcast();

  Timer? _pollTimer;
  Timer? _renewTimer;
  StreamSubscription<GenaNotifyRequest>? _genaSub;
  String? _genaSid;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _buffering = false;
  bool _hasAdvanced = false;
  bool _mediaOpened = false;
  bool _stopRequested = false;
  bool _polling = false;
  int _pollFailures = 0;
  bool _disposed = false;
  bool _genaActive = false;

  @override
  String get targetId => _device.udn;

  @override
  String get displayName =>
      _device.friendlyName.isEmpty ? _device.udn : _device.friendlyName;

  @override
  bool get isRemote => true;

  @override
  Stream<Duration> get positionStream => _positionCtrl.stream;

  @override
  Stream<Duration> get durationStream => _durationCtrl.stream;

  @override
  Stream<bool> get playingStream => _playingCtrl.stream;

  @override
  Stream<bool> get bufferingStream => _bufferingCtrl.stream;

  @override
  Stream<PlaybackCompleted> get completedStream => _completedCtrl.stream;

  @override
  Stream<void> get advancedStream => _advancedCtrl.stream;

  @override
  bool get playing => _playing;

  @override
  bool get buffering => _buffering;

  @override
  Duration get position => _position;

  @override
  Duration get duration => _duration;

  @override
  Future<void> open(PlaybackMedia media) async {
    _ensureNotDisposed();
    _stopRequested = false;
    _mediaOpened = true;
    _hasAdvanced = false;
    _pollFailures = 0;
    _setPosition(Duration.zero);
    if (media.duration != null) _setDuration(media.duration!);

    final metadata = DidlMetadata(
      title: media.title.isEmpty ? '未知歌曲' : media.title,
      resourceUrl: media.url,
      artist: media.artist.isEmpty ? null : media.artist,
      album: media.album.isEmpty ? null : media.album,
      albumArtUri: media.artUri?.toString(),
      mimeType: _mimeTypeOf(media.url),
      duration: media.duration,
    );
    await _avTransport.setAvTransportUriWithMetadata(metadata);
    await _avTransport.play();
    _setBuffering(true);
    await _startSync();
  }

  @override
  Future<void> play() async {
    _ensureNotDisposed();
    _stopRequested = false;
    await _avTransport.play();
    _setPlaying(true);
  }

  @override
  Future<void> pause() async {
    _ensureNotDisposed();
    await _avTransport.pause();
    _setPlaying(false);
  }

  @override
  Future<void> stop() async {
    _ensureNotDisposed();
    _stopRequested = true;
    await _avTransport.stop();
    _setPlaying(false);
    _setBuffering(false);
    _stopSync();
  }

  @override
  Future<void> seek(Duration position) async {
    _ensureNotDisposed();
    await _avTransport.seekToDuration(position);
    _setPosition(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    _ensureNotDisposed();
    final client = _renderingControl;
    if (client == null) return;
    await client.setVolume(volume.round().clamp(0, 100));
  }

  /// 读取渲染器当前音量（0-100）；设备没有 RenderingControl 时返回 null。
  Future<int?> getVolume() async {
    _ensureNotDisposed();
    final client = _renderingControl;
    if (client == null) return null;
    return client.getVolume();
  }

  @override
  Future<int?> readVolume() => getVolume();

  /// 静音/取消静音；设备没有 RenderingControl 时返回 false。
  @override
  Future<bool> setMute(bool mute) async {
    _ensureNotDisposed();
    final client = _renderingControl;
    if (client == null) return false;
    await client.setMute(mute);
    return true;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _stopSync();
    await _unsubscribeGena();
    final gena = _gena;
    _gena = null;
    if (gena != null) {
      try {
        await gena.close();
      } catch (_) {
        // 关闭失败不影响目标释放。
      }
    }
    await _positionCtrl.close();
    await _durationCtrl.close();
    await _playingCtrl.close();
    await _bufferingCtrl.close();
    await _completedCtrl.close();
    await _advancedCtrl.close();
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('DLNA 目标已释放');
  }

  // ---------------------------------------------------------------------------
  // 状态同步：GENA 优先，失败降级为轮询
  // ---------------------------------------------------------------------------

  Future<void> _startSync() async {
    if (_genaActive) return;
    if (enableGena) {
      final ok = await _tryStartGena();
      if (ok) {
        _genaActive = true;
        _startPolling();
        return;
      }
    }
    _startPolling();
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) => unawaited(_poll()));
    unawaited(_poll());
  }

  void _stopSync() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _renewTimer?.cancel();
    _renewTimer = null;
    _genaActive = false;
  }

  Future<bool> _tryStartGena() async {
    final service = _device.avTransport;
    final eventSubUrl = service?.eventSubUrl;
    if (eventSubUrl == null || eventSubUrl.isEmpty) return false;
    final gena = _gena ??= GenaClient();
    try {
      final address = await _localAddressResolver();
      await gena.startCallbackServer(
        address: address ?? InternetAddress.anyIPv4,
      );
      final info = await gena.subscribe(eventSubUrl: eventSubUrl);
      _genaSid = info.sid;
      _genaSub = gena.notifications?.listen(_onGenaNotify);
      final interval = info.renewInterval;
      _renewTimer = Timer.periodic(interval, (_) {
        unawaited(_renewGena(eventSubUrl, interval));
      });
      return true;
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        'DLNA GENA 订阅失败，降级为轮询',
        fields: {'udn': _device.udn, 'kind': e.toString()},
      );
      await _unsubscribeGena();
      return false;
    }
  }

  Future<void> _renewGena(String eventSubUrl, Duration interval) async {
    final gena = _gena;
    final sid = _genaSid;
    if (gena == null || sid == null || _disposed) return;
    try {
      final info = await gena.renew(
        eventSubUrl: eventSubUrl,
        sid: sid,
        timeoutSeconds: interval.inSeconds * 2,
      );
      _genaSid = info.sid;
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        'DLNA GENA 续订失败，后续靠轮询兜底',
        fields: {'udn': _device.udn, 'kind': e.toString()},
      );
      _renewTimer?.cancel();
      _renewTimer = null;
    }
  }

  Future<void> _unsubscribeGena() async {
    await _genaSub?.cancel();
    _genaSub = null;
    _renewTimer?.cancel();
    _renewTimer = null;
    final gena = _gena;
    final sid = _genaSid;
    _genaSid = null;
    final eventSubUrl = _device.avTransport?.eventSubUrl;
    if (gena == null || sid == null || eventSubUrl == null) return;
    try {
      await gena.unsubscribe(eventSubUrl: eventSubUrl, sid: sid);
    } catch (_) {
      // 设备可能已离线，忽略取消订阅失败。
    }
  }

  void _onGenaNotify(GenaNotifyRequest request) {
    if (_disposed) return;
    final props = parseGenaPropertySet(request.body);
    final lastChange = props['LastChange'];
    if (lastChange == null) return;
    final change = parseLastChange(lastChange);
    if (change.transportState != null) {
      _applyTransportState(change.transportState!);
    }
    if (change.currentTrackDuration != null) {
      _setDuration(change.currentTrackDuration!);
    } else if (change.currentMediaDuration != null) {
      _setDuration(change.currentMediaDuration!);
    }
  }

  Future<void> _poll() async {
    if (_polling || _disposed || !_mediaOpened) return;
    _polling = true;
    try {
      final info = await _avTransport.getTransportInfo();
      _applyTransportState(info.state);
      final pos = await _avTransport.getPositionInfo();
      if (pos.trackDuration != null && pos.trackDuration! > Duration.zero) {
        _setDuration(pos.trackDuration!);
      }
      if (pos.relTime != null) {
        _setPosition(pos.relTime!);
      }
      _pollFailures = 0;
    } catch (e) {
      _pollFailures++;
      AppLogger.instance.debug(
        LogModule.playback,
        'DLNA 状态轮询失败',
        fields: {'udn': _device.udn, 'failures': '$_pollFailures'},
      );
      if (_pollFailures >= 3) {
        _setPlaying(false);
        _setBuffering(false);
      }
    } finally {
      _polling = false;
    }
  }

  void _applyTransportState(String state) {
    final wasPlaying = _playing;
    switch (state) {
      case DlnaTransportState.playing:
        _setPlaying(true);
        _setBuffering(false);
      case DlnaTransportState.transitioning:
        _setPlaying(true);
        _setBuffering(true);
      case DlnaTransportState.paused:
        _setPlaying(false);
        _setBuffering(false);
      case DlnaTransportState.stopped:
      case DlnaTransportState.noMediaPresent:
        _setPlaying(false);
        _setBuffering(false);
        if (wasPlaying && _mediaOpened && !_stopRequested) {
          _emitCompleted();
        }
      default:
        break;
    }
  }

  void _emitCompleted() {
    if (_completedCtrl.isClosed) return;
    _completedCtrl.add(
      PlaybackCompleted(position: _position, duration: _duration),
    );
  }

  void _setPosition(Duration value) {
    if (_positionCtrl.isClosed) return;
    if (value != _position) {
      _position = value;
      _positionCtrl.add(value);
    }
    if (value > Duration.zero && !_hasAdvanced) {
      _hasAdvanced = true;
      if (!_advancedCtrl.isClosed) _advancedCtrl.add(null);
    }
  }

  void _setDuration(Duration value) {
    if (_durationCtrl.isClosed) return;
    if (value != _duration) {
      _duration = value;
      _durationCtrl.add(value);
    }
  }

  void _setPlaying(bool value) {
    if (_playingCtrl.isClosed) return;
    if (value != _playing) {
      _playing = value;
      _playingCtrl.add(value);
    }
  }

  void _setBuffering(bool value) {
    if (_bufferingCtrl.isClosed) return;
    if (value != _buffering) {
      _buffering = value;
      _bufferingCtrl.add(value);
    }
  }

  static String _mimeTypeOf(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (path.endsWith('.flac')) return 'audio/flac';
    if (path.endsWith('.wav')) return 'audio/wav';
    if (path.endsWith('.m4a') || path.endsWith('.mp4')) return 'audio/mp4';
    if (path.endsWith('.ogg') || path.endsWith('.opus')) return 'audio/ogg';
    if (path.endsWith('.aac')) return 'audio/aac';
    return 'audio/mpeg';
  }
}
