import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/data/av_transport_client.dart';
import 'package:pomelo/features/dlna/data/rendering_control_client.dart';
import 'package:pomelo/features/dlna/domain/didl_lite.dart';
import 'package:pomelo/features/dlna/domain/dlna_device.dart';
import 'package:pomelo/features/dlna/domain/dlna_error.dart';

/// 本地假 UPnP 设备：记录请求并根据动作名返回预设的 SOAP 响应。
class _FakeUpnpDevice {
  late HttpServer _server;
  final List<({String soapAction, String body})> requests = [];
  final Map<String, String> responses = {};
  final Map<String, int> faultCodes = {};

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final action = request.headers.value('soapaction') ?? '';
      requests.add((soapAction: action, body: body));
      final actionName = _extractAction(action);
      if (faultCodes.containsKey(actionName)) {
        request.response.statusCode = 500;
        request.response.headers.contentType = ContentType.text;
        request.response.write(
          _soapFault(faultCodes[actionName]!, 'UPnP error'),
        );
      } else {
        request.response.headers.contentType = ContentType('text', 'xml');
        request.response.write(responses[actionName] ?? '');
      }
      await request.response.close();
    });
  }

  Future<void> stop() => _server.close(force: true);

  static String _extractAction(String soapAction) {
    final idx = soapAction.lastIndexOf('#');
    if (idx < 0) return '';
    return soapAction.substring(idx + 1).replaceAll('"', '');
  }
}

String _envelope(String action, String inner) =>
    '''<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:${action}Response xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
      $inner
    </u:${action}Response>
  </s:Body>
</s:Envelope>''';

String _soapFault(int code, String desc) =>
    '''<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body>
    <s:Fault>
      <faultcode>s:Client</faultcode>
      <faultstring>UPnPError</faultstring>
      <detail>
        <UPnPError xmlns="urn:schemas-upnp-org:control-1-0">
          <errorCode>$code</errorCode>
          <errorDescription>$desc</errorDescription>
        </UPnPError>
      </detail>
    </s:Fault>
  </s:Body>
</s:Envelope>''';

DlnaService _service(String type, String base) => DlnaService(
  serviceType: type,
  serviceId: 'urn:upnp-org:serviceId:X',
  controlUrl: '$base/control',
);

void main() {
  group('SOAP 请求构造', () {
    test('buildSoapEnvelope 含命名空间、动作与转义参数', () {
      final body = buildSoapEnvelope(
        serviceType: 'urn:schemas-upnp-org:service:AVTransport:1',
        action: 'SetAVTransportURI',
        arguments: {
          'InstanceID': '0',
          'CurrentURI': 'http://192.168.1.2:8080/a?x=1&y=2',
          'CurrentURIMetaData': '<DIDL-Lite>&',
        },
      );
      expect(
        body,
        contains(
          '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"',
        ),
      );
      expect(
        body,
        contains(
          '<u:SetAVTransportURI xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">',
        ),
      );
      expect(body, contains('<InstanceID>0</InstanceID>'));
      expect(
        body,
        contains(
          '<CurrentURI>http://192.168.1.2:8080/a?x=1&amp;y=2</CurrentURI>',
        ),
      );
      expect(
        body,
        contains(
          '<CurrentURIMetaData>&lt;DIDL-Lite&gt;&amp;</CurrentURIMetaData>',
        ),
      );
    });

    test('参数保持插入顺序', () {
      final body = buildSoapEnvelope(
        serviceType: 'urn:s:A:1',
        action: 'A',
        arguments: const {'B': '2', 'A': '1'},
      );
      expect(body.indexOf('<B>'), lessThan(body.indexOf('<A>')));
    });
  });

  group('SOAP 响应与 Fault 解析', () {
    test('parseSoapResponseBody 提取输出参数', () {
      final xml = _envelope(
        'GetTransportInfo',
        '<CurrentTransportState>PLAYING</CurrentTransportState>'
            '<CurrentTransportStatus>OK</CurrentTransportStatus>'
            '<CurrentSpeed>1</CurrentSpeed>',
      );
      final outputs = parseSoapResponseBody(xml, 'GetTransportInfo');
      expect(outputs['CurrentTransportState'], 'PLAYING');
      expect(outputs['CurrentTransportStatus'], 'OK');
      expect(outputs['CurrentSpeed'], '1');
    });

    test('无命名空间前缀时也能解析', () {
      const xml =
          '<Envelope><Body><GetVolumeResponse>'
          '<CurrentVolume>42</CurrentVolume></GetVolumeResponse></Body></Envelope>';
      expect(parseSoapResponseBody(xml, 'GetVolume')['CurrentVolume'], '42');
    });

    test('畸形 XML 抛 DlnaParseException', () {
      expect(
        () => parseSoapResponseBody('<bad>', 'GetTransportInfo'),
        throwsA(isA<DlnaParseException>()),
      );
    });

    test('parseSoapFault 解析 UPnPError', () {
      final fault = parseSoapFault(
        _soapFault(701, 'Transition not available'),
      )!;
      expect(fault.code, 701);
      expect(fault.description, 'Transition not available');
      expect(fault.userMessage, contains('701'));
      expect(parseSoapFault('<ok/>'), isNull);
      expect(parseSoapFault('not xml'), isNull);
    });

    test('错误码映射到中文说明', () {
      expect(DlnaUpnpErrorCode.describe(401), contains('401'));
      expect(DlnaUpnpErrorCode.describe(501), contains('501'));
      expect(DlnaUpnpErrorCode.describe(701), contains('切换播放'));
      expect(DlnaUpnpErrorCode.describe(702), contains('没有可播放内容'));
      expect(DlnaUpnpErrorCode.describe(704), contains('读取媒体失败'));
      expect(DlnaUpnpErrorCode.describe(714), contains('音频格式'));
      expect(DlnaUpnpErrorCode.describe(716), contains('资源不可用'));
      expect(DlnaUpnpErrorCode.describe(718), contains('保护'));
      expect(DlnaUpnpErrorCode.describe(9999), contains('未知错误'));
    });
  });

  group('AvTransportClient 调用本地假设备', () {
    late _FakeUpnpDevice device;
    late AvTransportClient client;

    setUp(() async {
      device = _FakeUpnpDevice();
      await device.start();
      client = AvTransportClient(
        service: _service(DlnaServiceType.avTransport, device.baseUrl),
        timeout: const Duration(seconds: 2),
      );
    });

    tearDown(() async {
      client.close();
      await device.stop();
    });

    test('SetAVTransportURI 发送正确 SOAPACTION 与 DIDL-Lite', () async {
      device.responses['SetAVTransportURI'] = _envelope(
        'SetAVTransportURI',
        '',
      );
      const metadata = DidlMetadata(
        title: '晴天',
        artist: '周杰伦',
        resourceUrl: 'http://192.168.1.2:8080/audio.mp3',
        mimeType: 'audio/mpeg',
      );
      await client.setAvTransportUriWithMetadata(metadata);
      final req = device.requests.single;
      expect(
        req.soapAction,
        '"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI"',
      );
      expect(req.body, contains('<InstanceID>0</InstanceID>'));
      expect(
        req.body,
        contains('<CurrentURI>http://192.168.1.2:8080/audio.mp3</CurrentURI>'),
      );
      expect(req.body, contains('&lt;DIDL-Lite'));
      expect(req.body, contains('晴天'));
    });

    test('Play/Pause/Stop/Seek/Next/Previous/SetPlayMode 参数正确', () async {
      for (final action in [
        'Play',
        'Pause',
        'Stop',
        'Seek',
        'Next',
        'Previous',
        'SetPlayMode',
      ]) {
        device.responses[action] = _envelope(action, '');
      }
      await client.play();
      await client.pause();
      await client.stop();
      await client.seekToDuration(const Duration(seconds: 65));
      await client.next();
      await client.previous();
      await client.setPlayMode(playMode: DlnaPlayMode.repeatAll);

      expect(device.requests.map((r) => r.soapAction), [
        '"urn:schemas-upnp-org:service:AVTransport:1#Play"',
        '"urn:schemas-upnp-org:service:AVTransport:1#Pause"',
        '"urn:schemas-upnp-org:service:AVTransport:1#Stop"',
        '"urn:schemas-upnp-org:service:AVTransport:1#Seek"',
        '"urn:schemas-upnp-org:service:AVTransport:1#Next"',
        '"urn:schemas-upnp-org:service:AVTransport:1#Previous"',
        '"urn:schemas-upnp-org:service:AVTransport:1#SetPlayMode"',
      ]);
      final byAction = {
        for (final r in device.requests)
          r.soapAction.split('#').last.replaceAll('"', ''): r.body,
      };
      expect(byAction['Play'], contains('<Speed>1</Speed>'));
      expect(byAction['Seek'], contains('<Unit>REL_TIME</Unit>'));
      expect(byAction['Seek'], contains('<Target>0:01:05</Target>'));
      expect(
        byAction['SetPlayMode'],
        contains('<NewPlayMode>REPEAT_ALL</NewPlayMode>'),
      );
    });

    test('GetTransportInfo 解析状态', () async {
      device.responses['GetTransportInfo'] = _envelope(
        'GetTransportInfo',
        '<CurrentTransportState>PLAYING</CurrentTransportState>'
            '<CurrentTransportStatus>OK</CurrentTransportStatus>'
            '<CurrentSpeed>1</CurrentSpeed>',
      );
      final info = await client.getTransportInfo();
      expect(info.state, DlnaTransportState.playing);
      expect(info.isPlaying, isTrue);
      expect(info.status, 'OK');
      expect(info.speed, '1');
    });

    test('GetPositionInfo 解析时长、位置与曲目信息', () async {
      device.responses['GetPositionInfo'] = _envelope(
        'GetPositionInfo',
        '<Track>1</Track>'
            '<TrackDuration>0:04:29</TrackDuration>'
            '<TrackMetaData>&lt;DIDL-Lite/&gt;</TrackMetaData>'
            '<TrackURI>http://192.168.1.2:8080/audio.mp3</TrackURI>'
            '<RelTime>0:01:10</RelTime>'
            '<AbsTime>NOT_IMPLEMENTED</AbsTime>'
            '<RelCount>2147483647</RelCount>'
            '<AbsCount>10</AbsCount>',
      );
      final pos = await client.getPositionInfo();
      expect(pos.track, 1);
      expect(pos.trackDuration, const Duration(minutes: 4, seconds: 29));
      expect(pos.trackMetadata, '<DIDL-Lite/>');
      expect(pos.trackUri, 'http://192.168.1.2:8080/audio.mp3');
      expect(pos.relTime, const Duration(minutes: 1, seconds: 10));
      expect(pos.absTime, isNull);
      expect(pos.relCount, 2147483647);
      expect(pos.absCount, 10);
    });

    test(
      'GetMediaInfo / GetDeviceCapabilities / GetTransportSettings',
      () async {
        device.responses['GetMediaInfo'] = _envelope(
          'GetMediaInfo',
          '<NrTracks>1</NrTracks><MediaDuration>0:03:00</MediaDuration>'
              '<CurrentURI>http://x/a.mp3</CurrentURI>'
              '<CurrentURIMetaData></CurrentURIMetaData>'
              '<NextURI></NextURI><NextURIMetaData></NextURIMetaData>'
              '<PlayMedium>NETWORK</PlayMedium><RecordMedium>NOT_IMPLEMENTED</RecordMedium>'
              '<WriteStatus>NOT_IMPLEMENTED</WriteStatus>',
        );
        final media = await client.getMediaInfo();
        expect(media.nrTracks, 1);
        expect(media.mediaDuration, const Duration(minutes: 3));
        expect(media.currentUri, 'http://x/a.mp3');
        expect(media.currentUriMetadata, isNull);
        expect(media.playMedium, 'NETWORK');
        expect(media.recordMedium, 'NOT_IMPLEMENTED');

        device.responses['GetDeviceCapabilities'] = _envelope(
          'GetDeviceCapabilities',
          '<PlayMedia>NETWORK</PlayMedia><RecMedia>NOT_IMPLEMENTED</RecMedia>'
              '<RecQualityModes>NOT_IMPLEMENTED</RecQualityModes>',
        );
        final caps = await client.getDeviceCapabilities();
        expect(caps.playMedia, ['NETWORK']);
        expect(caps.recMedia, ['NOT_IMPLEMENTED']);
        expect(caps.recQualityModes, ['NOT_IMPLEMENTED']);

        device.responses['GetTransportSettings'] = _envelope(
          'GetTransportSettings',
          '<PlayMode>NORMAL</PlayMode><RecQualityMode>NOT_IMPLEMENTED</RecQualityMode>',
        );
        final settings = await client.getTransportSettings();
        expect(settings.playMode, 'NORMAL');
        expect(settings.recQualityMode, 'NOT_IMPLEMENTED');
      },
    );

    test('SOAP Fault 映射为 DlnaUpnpException', () async {
      device.faultCodes['Play'] = 701;
      await expectLater(
        client.play(),
        throwsA(
          isA<DlnaUpnpException>()
              .having((e) => e.code, 'code', 701)
              .having((e) => e.description, 'desc', 'UPnP error'),
        ),
      );
    });

    test('非 Fault 的 500 抛 DlnaHttpException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await utf8.decoder.bind(request).join();
        request.response.statusCode = 500;
        request.response.write('internal error');
        await request.response.close();
      });
      final badClient = AvTransportClient(
        service: _service(
          DlnaServiceType.avTransport,
          'http://127.0.0.1:${server.port}',
        ),
        timeout: const Duration(seconds: 2),
      );
      await expectLater(badClient.stop(), throwsA(isA<DlnaHttpException>()));
      badClient.close();
      await server.close(force: true);
    });
  });

  group('RenderingControlClient', () {
    late _FakeUpnpDevice device;
    late RenderingControlClient client;

    setUp(() async {
      device = _FakeUpnpDevice();
      await device.start();
      client = RenderingControlClient(
        service: _service(DlnaServiceType.renderingControl, device.baseUrl),
        timeout: const Duration(seconds: 2),
      );
    });

    tearDown(() async {
      client.close();
      await device.stop();
    });

    test('GetVolume / SetVolume', () async {
      device.responses['GetVolume'] = _envelope(
        'GetVolume',
        '<CurrentVolume>35</CurrentVolume>',
      );
      device.responses['SetVolume'] = _envelope('SetVolume', '');
      expect(await client.getVolume(), 35);
      await client.setVolume(60);
      expect(
        device.requests.first.soapAction,
        contains('RenderingControl:1#GetVolume'),
      );
      expect(device.requests.first.body, contains('<Channel>Master</Channel>'));
      expect(
        device.requests.last.body,
        contains('<DesiredVolume>60</DesiredVolume>'),
      );
    });

    test('GetMute / SetMute', () async {
      device.responses['GetMute'] = _envelope(
        'GetMute',
        '<CurrentMute>1</CurrentMute>',
      );
      device.responses['SetMute'] = _envelope('SetMute', '');
      expect(await client.getMute(), isTrue);
      await client.setMute(false);
      expect(
        device.requests.last.body,
        contains('<DesiredMute>0</DesiredMute>'),
      );
    });

    test('GetVolume 缺少参数时抛错', () async {
      device.responses['GetVolume'] = _envelope('GetVolume', '');
      await expectLater(client.getVolume(), throwsA(isA<StateError>()));
    });

    test('音量错误码 601 映射', () async {
      device.faultCodes['SetVolume'] = 601;
      await expectLater(
        client.setVolume(999),
        throwsA(
          isA<DlnaUpnpException>()
              .having((e) => e.code, 'code', 601)
              .having((e) => e.userMessage, 'msg', contains('601')),
        ),
      );
    });
  });
}
