import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/application/dlna_renderer_target.dart';
import 'package:pomelo/features/dlna/data/av_transport_client.dart';
import 'package:pomelo/features/dlna/domain/didl_lite.dart';
import 'package:pomelo/features/dlna/domain/dlna_device.dart';
import 'package:pomelo/features/playback/domain/playback_target.dart';

/// 本地假 UPnP 渲染器：记录 SOAP 动作并按状态机返回响应。
class _FakeRenderer {
  late HttpServer _server;
  final List<({String action, String body})> requests = [];
  String transportState = DlnaTransportState.playing;
  Duration position = Duration.zero;
  Duration duration = const Duration(minutes: 3);
  int volume = 30;
  bool mute = false;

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
          '<TrackDuration>${formatUpnpDuration(duration)}</TrackDuration>'
          '<TrackMetaData></TrackMetaData>'
          '<TrackURI></TrackURI>'
          '<RelTime>${formatUpnpDuration(position)}</RelTime>'
          '<AbsTime>${formatUpnpDuration(position)}</AbsTime>'
          '<RelCount>0</RelCount>'
          '<AbsCount>0</AbsCount>',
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

  static String _envelope(
    String action,
    String inner, {
    String service = 'AVTransport',
  }) =>
      '''<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:${action}Response xmlns:u="urn:schemas-upnp-org:service:$service:1">
      $inner
    </u:${action}Response>
  </s:Body>
</s:Envelope>''';
}

DlnaDevice _deviceOf(_FakeRenderer renderer) => DlnaDevice(
  udn: 'uuid:fake-renderer',
  friendlyName: '客厅音箱',
  deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
  location: '${renderer.baseUrl}/desc.xml',
  services: [
    DlnaService(
      serviceType: DlnaServiceType.avTransport,
      serviceId: 'urn:upnp-org:serviceId:AVTransport',
      controlUrl: '${renderer.baseUrl}/control/avt',
      eventSubUrl: '${renderer.baseUrl}/event/avt',
    ),
    DlnaService(
      serviceType: DlnaServiceType.renderingControl,
      serviceId: 'urn:upnp-org:serviceId:RenderingControl',
      controlUrl: '${renderer.baseUrl}/control/rc',
    ),
  ],
);

void main() {
  late _FakeRenderer renderer;
  late DlnaRendererTarget target;

  setUp(() async {
    renderer = _FakeRenderer();
    await renderer.start();
    target = DlnaRendererTarget(
      device: _deviceOf(renderer),
      enableGena: false,
      pollInterval: const Duration(milliseconds: 50),
    );
  });

  tearDown(() async {
    await target.dispose();
    await renderer.stop();
  });

  test('标识为远端渲染器', () {
    expect(target.targetId, 'uuid:fake-renderer');
    expect(target.displayName, '客厅音箱');
    expect(target.isRemote, isTrue);
  });

  test('open 发送带 DIDL-Lite 元数据的 SetAVTransportURI 并 Play', () async {
    await target.open(
      const PlaybackMedia(
        id: 't1',
        url: 'http://192.168.1.2:8080/stream/abc',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        duration: Duration(minutes: 4, seconds: 29),
      ),
    );
    final setUri = renderer.requests.firstWhere(
      (r) => r.action == 'SetAVTransportURI',
    );
    expect(setUri.body, contains('http://192.168.1.2:8080/stream/abc'));
    expect(setUri.body, contains('晴天'));
    expect(setUri.body, contains('周杰伦'));
    expect(setUri.body, contains('DIDL-Lite'));
    expect(
      renderer.requests.any((r) => r.action == 'Play'),
      isTrue,
      reason: 'open 后应紧接着调用 Play',
    );
  });

  test('pause/play/seek/stop 调用对应 SOAP 动作', () async {
    await target.open(
      const PlaybackMedia(
        id: 't1',
        url: 'http://192.168.1.2:8080/a',
        title: 'A',
      ),
    );
    renderer.requests.clear();

    await target.pause();
    expect(renderer.requests.any((r) => r.action == 'Pause'), isTrue);
    expect(target.playing, isFalse);

    await target.play();
    expect(renderer.requests.any((r) => r.action == 'Play'), isTrue);
    expect(target.playing, isTrue);

    await target.seek(const Duration(seconds: 42));
    final seekReq = renderer.requests.lastWhere((r) => r.action == 'Seek');
    expect(seekReq.body, contains('REL_TIME'));
    expect(seekReq.body, contains('0:00:42'));
    expect(target.position, const Duration(seconds: 42));

    await target.stop();
    expect(renderer.requests.any((r) => r.action == 'Stop'), isTrue);
    expect(target.playing, isFalse);
  });

  test('轮询更新位置/时长，并只在首次推进时发 advanced', () async {
    renderer.position = const Duration(seconds: 5);
    final positions = <Duration>[];
    final advanced = <void>[];
    final subPos = target.positionStream.listen(positions.add);
    final subAdv = target.advancedStream.listen(advanced.add);
    addTearDown(subPos.cancel);
    addTearDown(subAdv.cancel);

    await target.open(
      const PlaybackMedia(
        id: 't1',
        url: 'http://192.168.1.2:8080/a',
        title: 'A',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(positions, contains(const Duration(seconds: 5)));
    expect(target.duration, const Duration(minutes: 3));
    expect(advanced, hasLength(1));

    renderer.position = const Duration(seconds: 20);
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(target.position, const Duration(seconds: 20));
    expect(advanced, hasLength(1), reason: 'advanced 每曲只发一次');
  });

  test('设备转为 STOPPED 时发出 PlaybackCompleted；用户主动 stop 不发', () async {
    final completed = <void>[];
    final sub = target.completedStream.listen(completed.add);
    addTearDown(sub.cancel);

    await target.open(
      const PlaybackMedia(
        id: 't1',
        url: 'http://192.168.1.2:8080/a',
        title: 'A',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    renderer.position = const Duration(minutes: 3);
    renderer.transportState = DlnaTransportState.stopped;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(completed, hasLength(1));

    // 再次 open 后用户主动 stop，不应再发 completed。
    renderer.transportState = DlnaTransportState.playing;
    await target.open(
      const PlaybackMedia(
        id: 't2',
        url: 'http://192.168.1.2:8080/b',
        title: 'B',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final before = completed.length;
    renderer.transportState = DlnaTransportState.stopped;
    await target.stop();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(completed.length, before);
  });

  test('音量控制走 RenderingControl', () async {
    final volume = await target.getVolume();
    expect(volume, 30);
    await target.setVolume(72);
    expect(
      renderer.requests.lastWhere((r) => r.action == 'SetVolume').body,
      contains('<DesiredVolume>72</DesiredVolume>'),
    );
    await target.setMute(true);
    expect(renderer.requests.any((r) => r.action == 'SetMute'), isTrue);
  });

  test('没有 RenderingControl 服务时 setVolume 静默跳过', () async {
    final noRc = DlnaDevice(
      udn: 'uuid:no-rc',
      friendlyName: '无音量设备',
      deviceType: 'urn:schemas-upnp-org:device:MediaRenderer:1',
      location: '${renderer.baseUrl}/desc.xml',
      services: [
        DlnaService(
          serviceType: DlnaServiceType.avTransport,
          serviceId: 'urn:upnp-org:serviceId:AVTransport',
          controlUrl: '${renderer.baseUrl}/control/avt',
        ),
      ],
    );
    final other = DlnaRendererTarget(
      device: noRc,
      avTransport: AvTransportClient(service: noRc.avTransport!),
      enableGena: false,
      pollInterval: const Duration(milliseconds: 50),
    );
    addTearDown(other.dispose);
    await other.setVolume(50);
    expect(await other.getVolume(), isNull);
    expect(await other.setMute(true), isFalse);
  });
}
