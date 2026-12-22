import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/dlna/application/dlna_cast_controller.dart';
import 'package:pomelo/features/dlna/application/dlna_renderer_target.dart';
import 'package:pomelo/features/dlna/domain/dlna_device.dart';
import 'package:pomelo/features/dlna/data/av_transport_client.dart' show DlnaTransportState;
import 'package:pomelo/features/playback/application/playback_orchestrator.dart';
import 'package:pomelo/features/playback/application/player_actions.dart';
import 'package:pomelo/features/playback/application/source_plan.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/features/playback/domain/playback_completed.dart';
import 'package:pomelo/features/playback/domain/playback_output.dart';
import 'package:pomelo/features/playback/domain/playback_ports.dart';
import 'package:pomelo/features/playback/domain/playback_target.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/playback/data/playback_proxy_adapter.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/network/network_status.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 本地假 UPnP 渲染器：记录 SOAP 动作并按状态机返回响应。
class _FakeRenderer {
  late HttpServer _server;
  final List<({String action, String body})> requests = [];
  String transportState = DlnaTransportState.playing;
  Duration position = Duration.zero;
  Duration duration = const Duration(minutes: 3);
  int volume = 30;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final action = _actionOf(request.headers.value('soapaction') ?? '');
      requests.add((action: action, body: body));
      request.response.headers.contentType = ContentType('text', 'xml');
      request.response.add(utf8.encode(_response(action)));
      await request.response.close();
    });
  }

  Future<void> stop() => _server.close(force: true);

  static String _actionOf(String soapAction) {
    final idx = soapAction.lastIndexOf('#');
    if (idx < 0) return '';
    return soapAction.substring(idx + 1).replaceAll('"', '');
  }

  String _response(String action) {
    switch (action) {
      case 'GetTransportInfo':
        return _envelope(
          action,
          '<CurrentTransportState>$transportState</CurrentTransportState>'
              '<CurrentTransportStatus>OK</CurrentTransportStatus>'
              '<CurrentSpeed>1</CurrentSpeed>',
        );
      case 'GetPositionInfo':
        return _envelope(
          action,
          '<Track>1</Track>'
              '<TrackDuration>0:03:00</TrackDuration>'
              '<RelTime>${_fmt(position)}</RelTime>'
              '<AbsTime>${_fmt(position)}</AbsTime>',
        );
      case 'GetVolume':
        return _envelope(
          action,
          '<CurrentVolume>$volume</CurrentVolume>',
          service: 'RenderingControl',
        );
      default:
        return _envelope(action, '');
    }
  }

  static String _fmt(Duration d) =>
      '${d.inHours}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:'
      '${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  static String _envelope(
    String action,
    String inner, {
    String service = 'AVTransport',
  }) =>
      '''<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body>
    <u:${action}Response xmlns:u="urn:schemas-upnp-org:service:$service:1">
      $inner
    </u:${action}Response>
  </s:Body>
</s:Envelope>''';
}

DlnaDevice _deviceOf(_FakeRenderer renderer) => DlnaDevice(
  udn: 'uuid:cast-test',
  friendlyName: '客厅音箱',
  deviceType: DlnaDeviceType.mediaRenderer,
  location: '${renderer.baseUrl}/desc.xml',
  services: [
    DlnaService(
      serviceType: DlnaServiceType.avTransport,
      serviceId: 'urn:upnp-org:serviceId:AVTransport',
      controlUrl: '${renderer.baseUrl}/control/avt',
    ),
    DlnaService(
      serviceType: DlnaServiceType.renderingControl,
      serviceId: 'urn:upnp-org:serviceId:RenderingControl',
      controlUrl: '${renderer.baseUrl}/control/rc',
    ),
  ],
);

Track _pluginTrack({
  String title = '晴天',
  String artwork = '',
  String pluginId = 'pm.demo',
}) => Track(
  title: title,
  artists: const ['周杰伦'],
  album: '叶惠美',
  artwork: artwork,
  duration: const Duration(minutes: 4, seconds: 29),
  trackSources: [
    TrackSource(id: 'track-1', pluginId: pluginId, sourceKey: 'kg'),
  ],
);


class _AlwaysOnline extends NetworkStatusNotifier {
  @override
  NetworkStatus build() => NetworkStatus.onlineStatus;
}

class _AlwaysForeground extends PlaybackForegroundNotifier {
  @override
  bool build() => true;
}

/// 最小假播放宿主：只记录调用。
class _FakeHost implements PlaybackHost {
  final List<String> calls = [];
  @override
  String? loadedId;
  @override
  bool hasLoaded(String? id) => id != null && id == loadedId;
  @override
  bool userPaused = false;
  @override
  bool playing = false;
  @override
  bool buffering = false;
  @override
  Duration position = Duration.zero;
  @override
  Duration duration = Duration.zero;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<bool> get bufferingStream => const Stream.empty();
  @override
  Stream<PlaybackCompleted> get playbackCompletedStream =>
      const Stream.empty();
  @override
  Stream<void> get advancedStream => const Stream.empty();
  @override
  Duration? resumePositionFor(String id) => null;
  @override
  void clearResumeState() {}
  @override
  void expectSeekTo(Duration target) {}
  @override
  void clearSeekExpectation() {}
  @override
  Future<bool> waitUntilReady({Duration timeout = const Duration(seconds: 8)}) async =>
      true;
  @override
  void updateQueueIndex(int index) {}
  @override
  Future<void> open(
    String url, {
    Map<String, String>? headers,
    MediaMeta? meta,
    Duration? start,
    Duration? end,
  }) async {
    calls.add('open');
  }

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> seek(Duration position) async => calls.add('seek');
  @override
  Future<void> setVolume(double volume) async => calls.add('setVolume');
}

/// 最小假输出：满足 playbackOutputProvider 的读取。
class _FakeOutput implements PlaybackOutput {
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<Duration> get effectiveDurationStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<bool> get bufferingStream => const Stream.empty();
  @override
  Stream<double> get volumeStream => const Stream.empty();
  @override
  Stream<double> get speedStream => const Stream.empty();
  @override
  bool get playing => false;
  @override
  bool get buffering => false;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => Duration.zero;
  @override
  Duration get effectiveDuration => Duration.zero;
  @override
  double get volume => 100;
  @override
  bool get muted => false;
  @override
  double get speed => 1;
  @override
  bool get isRemote => false;
  @override
  String? get remoteName => null;
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> toggleMute() async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  void updateQueueIndex(int index) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late MediaProxyServer proxy;
  late _FakeRenderer renderer;
  late ProviderContainer container;

  ProviderContainer buildContainer({_FakeRenderer? targetRenderer}) {
    return ProviderContainer(
      overrides: [
        dlnaCastProvider.overrideWith(
          () => DlnaCastController(
            proxy: MediaProxyAdapter(proxy),
            useOrchestrator: false,
            targetFactory: (device) => DlnaRendererTarget(
              device: device,
              enableGena: false,
              pollInterval: const Duration(milliseconds: 50),
            ),
          ),
        ),
      ],
    );
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_dlna_cast');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    proxy = (await MediaProxyServer.start())!;
    renderer = _FakeRenderer();
    await renderer.start();
    container = buildContainer();
  });

  tearDown(() async {
    container.dispose();
    await proxy.disableLan();
    await renderer.stop();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('投送曲目：开启 LAN、登记曲目、SetAVTransportURI + Play', () async {
    if (await MediaProxyServer.pickLanIpv4() == null) {
      // 无局域网网卡的环境（仅回环的容器）：无法构造 LAN 地址，跳过。
      return;
    }
    final sub = container.listen(dlnaCastProvider, (_, _) {});
    addTearDown(sub.close);
    final controller = container.read(dlnaCastProvider.notifier);

    final ok = await controller.cast(
      _pluginTrack(artwork: 'https://img.example.com/cover.jpg'),
      _deviceOf(renderer),
    );
    expect(ok, isTrue);
    final state = container.read(dlnaCastProvider);
    expect(state.casting, isTrue);
    expect(state.connecting, isFalse);
    expect(state.playing, isTrue);
    expect(state.device?.udn, 'uuid:cast-test');
    expect(state.trackTitle, '晴天');
    expect(proxy.lanListening, isTrue);

    final setUri = renderer.requests.firstWhere(
      (r) => r.action == 'SetAVTransportURI',
    );
    final lanBase = proxy.lanBaseUrl!;
    expect(setUri.body, contains(lanBase));
    expect(setUri.body, contains('/media?type=track'));
    expect(setUri.body, contains('晴天'));
    expect(
      setUri.body,
      contains('/media?type=cover'),
      reason: '封面应转成局域网代理地址',
    );
    expect(
      renderer.requests.any((r) => r.action == 'Play'),
      isTrue,
    );

    // 轮询到渲染器音量后写入状态。
    for (var i = 0; i < 20; i++) {
      if (container.read(dlnaCastProvider).volume != null) break;
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(container.read(dlnaCastProvider).volume, 30);
  });

  test('控制：暂停/继续、seek、音量都转发到渲染器', () async {
    if (await MediaProxyServer.pickLanIpv4() == null) return;
    final sub = container.listen(dlnaCastProvider, (_, _) {});
    addTearDown(sub.close);
    final controller = container.read(dlnaCastProvider.notifier);
    await controller.cast(_pluginTrack(), _deviceOf(renderer));
    renderer.requests.clear();

    await controller.togglePlayPause();
    expect(renderer.requests.any((r) => r.action == 'Pause'), isTrue);
    expect(container.read(dlnaCastProvider).playing, isFalse);

    await controller.togglePlayPause();
    expect(renderer.requests.any((r) => r.action == 'Play'), isTrue);
    expect(container.read(dlnaCastProvider).playing, isTrue);

    await controller.seek(const Duration(seconds: 42));
    expect(
      renderer.requests.lastWhere((r) => r.action == 'Seek').body,
      contains('0:00:42'),
    );
    expect(
      container.read(dlnaCastProvider).position,
      const Duration(seconds: 42),
    );

    await controller.setVolume(72);
    expect(
      renderer.requests.lastWhere((r) => r.action == 'SetVolume').body,
      contains('<DesiredVolume>72</DesiredVolume>'),
    );
    expect(container.read(dlnaCastProvider).volume, 72);
  });

  test('停止投送：向设备发 Stop、关闭 LAN 监听并清空状态', () async {
    if (await MediaProxyServer.pickLanIpv4() == null) return;
    final sub = container.listen(dlnaCastProvider, (_, _) {});
    addTearDown(sub.close);
    final controller = container.read(dlnaCastProvider.notifier);
    await controller.cast(_pluginTrack(), _deviceOf(renderer));
    expect(proxy.lanListening, isTrue);
    renderer.requests.clear();

    await controller.stop();
    expect(renderer.requests.any((r) => r.action == 'Stop'), isTrue);
    expect(proxy.lanListening, isFalse);
    final state = container.read(dlnaCastProvider);
    expect(state.casting, isFalse);
    expect(state.device, isNull);
    expect(state.trackTitle, isNull);
  });

  test('目标缺少 AVTransport 时投送失败、关闭 LAN 并给出中文错误', () async {
    if (await MediaProxyServer.pickLanIpv4() == null) return;
    final sub = container.listen(dlnaCastProvider, (_, _) {});
    addTearDown(sub.close);
    final controller = container.read(dlnaCastProvider.notifier);
    const broken = DlnaDevice(
      udn: 'uuid:broken',
      friendlyName: '无服务设备',
      deviceType: DlnaDeviceType.mediaRenderer,
      location: 'http://127.0.0.1:1/desc.xml',
    );
    final ok = await controller.cast(_pluginTrack(), broken);
    expect(ok, isFalse);
    final state = container.read(dlnaCastProvider);
    expect(state.casting, isFalse);
    expect(state.error, contains('投送失败'));
    expect(proxy.lanListening, isFalse);
  });

  test('没有任何可用来源的曲目无法构造投送地址', () async {
    if (await MediaProxyServer.pickLanIpv4() == null) return;
    final sub = container.listen(dlnaCastProvider, (_, _) {});
    addTearDown(sub.close);
    final controller = container.read(dlnaCastProvider.notifier);
    const bare = Track(title: '无来源', artists: ['未知']);
    final ok = await controller.cast(bare, _deviceOf(renderer));
    expect(ok, isFalse);
    final state = container.read(dlnaCastProvider);
    expect(state.casting, isFalse);
    expect(state.error, contains('无法构造局域网播放地址'));
    expect(proxy.lanListening, isFalse);
  });

  group('编排模式', () {
    ProviderContainer buildOrchestratedContainer(_FakeHost host) {
      late final ProviderContainer container;
      container = ProviderContainer(
        overrides: [
          networkStatusProvider.overrideWith(_AlwaysOnline.new),
          playbackForegroundProvider.overrideWith(_AlwaysForeground.new),
          playbackOutputProvider.overrideWithValue(_FakeOutput()),
          dlnaCastProvider.overrideWith(
            () => DlnaCastController(
              proxy: MediaProxyAdapter(proxy),
              useOrchestrator: true,
            ),
          ),
          playerActionsProvider.overrideWith((ref) {
            final orchestrator = PlaybackOrchestrator(
              ref: ref,
              host: host,
              proxy: MediaProxyAdapter(proxy),
              resolver: SourceResolver(ref),
              remoteTargetFactory: (key) async => DlnaRendererTarget(
                device: _deviceOf(renderer),
                enableGena: false,
                pollInterval: const Duration(milliseconds: 50),
              ),
              remoteMediaPlanner: (item, proxyPort) async {
                if (proxyPort == null) return null;
                return SourcePlanner(SourceResolver(ref)).buildLanMedia(
                  item,
                  proxy: proxyPort,
                  quality: 'standard',
                );
              },
            );
            return PlayerActions(orchestrator);
          }),
        ],
      );
      return container;
    }

    test('投送走编排层：停本地、开启 LAN 并绑定远端目标', () async {
      if (await MediaProxyServer.pickLanIpv4() == null) return;
      final host = _FakeHost();
      final orchestrated = buildOrchestratedContainer(host);
      addTearDown(orchestrated.dispose);
      final sub = orchestrated.listen(dlnaCastProvider, (_, _) {});
      addTearDown(sub.close);

      final ok = await orchestrated
          .read(dlnaCastProvider.notifier)
          .cast(_pluginTrack(), _deviceOf(renderer));
      expect(ok, isTrue);
      expect(host.calls, contains('stop'));
      expect(proxy.lanListening, isTrue);
      expect(renderer.requests.any((r) => r.action == 'SetAVTransportURI'), isTrue);

      await orchestrated.read(dlnaCastProvider.notifier).stop();
      expect(proxy.lanListening, isFalse);
      expect(orchestrated.read(dlnaCastProvider).casting, isFalse);
    });
  });

}
