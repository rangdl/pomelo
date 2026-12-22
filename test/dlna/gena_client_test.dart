import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/data/dlna_network.dart';
import 'package:pomelo/features/dlna/data/gena_client.dart';
import 'package:pomelo/features/dlna/domain/didl_lite.dart';
import 'package:pomelo/features/dlna/domain/dlna_error.dart';

void main() {
  group('GENA 头部与属性解析', () {
    test('parseGenaTimeoutHeader', () {
      expect(parseGenaTimeoutHeader('Second-1800'), 1800);
      expect(parseGenaTimeoutHeader('second-60'), 60);
      expect(parseGenaTimeoutHeader('Second-infinite'), isNull);
      expect(parseGenaTimeoutHeader(''), isNull);
      expect(parseGenaTimeoutHeader(null), isNull);
    });

    test('parseSubscribeResponse 需要 SID', () {
      final info = parseSubscribeResponse({
        'SID': 'uuid:sub-1',
        'TIMEOUT': 'Second-300',
      });
      expect(info.sid, 'uuid:sub-1');
      expect(info.timeoutSeconds, 300);
      expect(info.renewInterval, const Duration(seconds: 150));
      expect(
        () => parseSubscribeResponse({'TIMEOUT': 'Second-300'}),
        throwsA(isA<DlnaParseException>()),
      );
    });

    test('续订间隔有 30 秒下限且支持无限超时', () {
      final short = GenaSubscriptionInfo(sid: 's', timeoutSeconds: 20);
      expect(short.renewInterval, const Duration(seconds: 30));
      final infinite = GenaSubscriptionInfo(sid: 's', timeoutSeconds: null);
      expect(infinite.renewInterval, const Duration(seconds: 900));
    });

    test('parseGenaPropertySet 提取属性名与值', () {
      const xml = '''<?xml version="1.0"?>
<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">
  <e:property>
    <LastChange>&lt;Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/"&gt;&lt;InstanceID val="0"&gt;&lt;TransportState val="PLAYING"/&gt;&lt;/InstanceID&gt;&lt;/Event&gt;</LastChange>
  </e:property>
</e:propertyset>''';
      final props = parseGenaPropertySet(xml);
      expect(props.keys, ['LastChange']);
      expect(props['LastChange'], contains('TransportState val="PLAYING"'));
      expect(parseGenaPropertySet('not xml'), isEmpty);
      expect(parseGenaPropertySet(''), isEmpty);
    });
  });

  group('LastChange 解析', () {
    test('解析 AVTransport 状态与曲目信息', () {
      const xml = '''<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">
  <InstanceID val="0">
    <TransportState val="PAUSED_PLAYBACK"/>
    <TransportStatus val="OK"/>
    <CurrentTrackURI val="http://192.168.1.2:8080/a.mp3"/>
    <CurrentTrackDuration val="0:04:29"/>
    <CurrentTrackMetaData val="&lt;DIDL-Lite/&gt;"/>
    <CurrentMediaDuration val="0:04:30"/>
  </InstanceID>
</Event>''';
      final change = parseLastChange(xml);
      expect(change.transportState, 'PAUSED_PLAYBACK');
      expect(change.transportStatus, 'OK');
      expect(change.currentTrackUri, 'http://192.168.1.2:8080/a.mp3');
      expect(
        change.currentTrackDuration,
        const Duration(minutes: 4, seconds: 29),
      );
      expect(change.currentTrackMetadata, '<DIDL-Lite/>');
      expect(
        change.currentMediaDuration,
        const Duration(minutes: 4, seconds: 30),
      );
    });

    test('解析 RenderingControl 音量与静音', () {
      const xml = '''<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/">
  <InstanceID val="0">
    <Volume channel="Master" val="55"/>
    <Mute channel="Master" val="1"/>
  </InstanceID>
</Event>''';
      final change = parseLastChange(xml);
      expect(change.volume, 55);
      expect(change.mute, isTrue);
      expect(change.transportState, isNull);
    });

    test('空值与畸形 XML 返回空对象', () {
      expect(parseLastChange(null).transportState, isNull);
      expect(parseLastChange('').volume, isNull);
      expect(parseLastChange('<Event>').volume, isNull);
    });
  });

  group('GenaClient 对本地假设备', () {
    late HttpServer server;
    final received = <({String method, Map<String, String> headers})>[];
    var subscribeStatus = 200;
    late String baseUrl;

    setUp(() async {
      received.clear();
      subscribeStatus = 200;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((request) async {
        final headers = <String, String>{};
        request.headers.forEach((name, values) {
          headers[name.toLowerCase()] = values.join(', ');
        });
        received.add((method: request.method, headers: headers));
        await request.drain<void>();
        request.response.statusCode = subscribeStatus;
        if (subscribeStatus == 200) {
          request.response.headers.set('SID', 'uuid:sub-1');
          request.response.headers.set('TIMEOUT', 'Second-1800');
        }
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('SUBSCRIBE 携带 CALLBACK/NT/TIMEOUT', () async {
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      final info = await client.subscribe(
        eventSubUrl: '$baseUrl/event',
        callbackUrl: 'http://192.168.1.2:9999/dlna/notify',
      );
      expect(info.sid, 'uuid:sub-1');
      expect(info.timeoutSeconds, 1800);
      expect(info.renewInterval, const Duration(seconds: 900));
      expect(client.current?.sid, 'uuid:sub-1');
      final req = received.single;
      expect(req.method, 'SUBSCRIBE');
      expect(req.headers['callback'], '<http://192.168.1.2:9999/dlna/notify>');
      expect(req.headers['nt'], 'upnp:event');
      expect(req.headers['timeout'], 'Second-1800');
      client.close();
    });

    test('SUBSCRIBE 失败时抛 DlnaHttpException', () async {
      subscribeStatus = 412;
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      await expectLater(
        client.subscribe(
          eventSubUrl: '$baseUrl/event',
          callbackUrl: 'http://192.168.1.2:9999/n',
        ),
        throwsA(isA<DlnaHttpException>()),
      );
      client.close();
    });

    test('renew 携带 SID 且不带 NT/CALLBACK', () async {
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      await client.renew(eventSubUrl: '$baseUrl/event', sid: 'uuid:sub-1');
      final req = received.single;
      expect(req.method, 'SUBSCRIBE');
      expect(req.headers['sid'], 'uuid:sub-1');
      expect(req.headers['timeout'], 'Second-1800');
      expect(req.headers.containsKey('nt'), isFalse);
      expect(req.headers.containsKey('callback'), isFalse);
      client.close();
    });

    test('unsubscribe 携带 SID 并清空当前订阅', () async {
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      await client.subscribe(
        eventSubUrl: '$baseUrl/event',
        callbackUrl: 'http://192.168.1.2:9999/n',
      );
      await client.unsubscribe(
        eventSubUrl: '$baseUrl/event',
        sid: 'uuid:sub-1',
      );
      expect(client.current, isNull);
      final last = received.last;
      expect(last.method, 'UNSUBSCRIBE');
      expect(last.headers['sid'], 'uuid:sub-1');
      client.close();
    });

    test('未启动回调服务且无 callbackUrl 时抛 StateError', () async {
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      await expectLater(
        client.subscribe(eventSubUrl: '$baseUrl/event'),
        throwsA(isA<StateError>()),
      );
      client.close();
    });
  });

  group('本地回调服务接收 NOTIFY', () {
    test('默认 HttpServer 回调可收到事件并回 200', () async {
      final server = await HttpGenaCallbackServer.bind(
        address: InternetAddress.loopbackIPv4,
        path: '/dlna/notify',
      );
      final events = <GenaEvent>[];
      final sub = server.notifications.listen((request) {
        final props = parseGenaPropertySet(request.body);
        events.add(
          GenaEvent(
            sid: request.headers['sid'] ?? '',
            seq: int.tryParse(request.headers['seq'] ?? '') ?? 0,
            propertySet: props,
          ),
        );
      });

      // 用 GenaClient 驱动真实订阅 + 本地回调，模拟设备推送 NOTIFY。
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
        serverFactory: ({
          InternetAddress? address,
          int port = 0,
          String path = '/dlna/notify',
        }) async => server,
      );
      await client.startCallbackServer(address: InternetAddress.loopbackIPv4);
      expect(client.callbackUrl, 'http://127.0.0.1:${server.port}/dlna/notify');

      final http = HttpClient();
      final request = await http.openUrl(
        'NOTIFY',
        Uri.parse(client.callbackUrl!),
      );
      request.headers.set('SID', 'uuid:sub-1');
      request.headers.set('SEQ', '1');
      request.headers.set('NT', 'upnp:event');
      request.headers.set('NTS', 'upnp:propchange');
      const body =
          '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
          '<e:property><LastChange>&lt;Event&gt;&lt;InstanceID val="0"&gt;'
          '&lt;TransportState val="STOPPED"/&gt;'
          '&lt;/InstanceID&gt;&lt;/Event&gt;</LastChange></e:property>'
          '</e:propertyset>';
      request.write(body);
      final response = await request.close();
      expect(response.statusCode, 200);
      await response.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(events, hasLength(1));
      expect(events.single.sid, 'uuid:sub-1');
      expect(events.single.seq, 1);
      final change = parseLastChange(
        events.single.lastChange
            ?.replaceAll('&lt;', '<')
            .replaceAll('&gt;', '>'),
      );
      expect(change.transportState, 'STOPPED');

      await sub.cancel();
      await client.close();
      http.close(force: true);
    });

    test('可注入假回调服务与假设备流程', () async {
      final fake = _FakeCallbackServer();
      final client = GenaClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
        serverFactory: ({
          InternetAddress? address,
          int port = 0,
          String path = '/dlna/notify',
        }) async => fake,
      );
      await client.startCallbackServer(
        address: InternetAddress.loopbackIPv4,
        port: 12345,
      );
      expect(client.callbackUrl, 'http://127.0.0.1:12345/dlna/notify');
      final received = <GenaNotifyRequest>[];
      client.notifications!.listen(received.add);
      fake.push(
        const GenaNotifyRequest(
          method: 'NOTIFY',
          uri: '/dlna/notify',
          headers: {'sid': 'uuid:x'},
          body: '<e:propertyset/>',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(received, hasLength(1));
      await client.close();
      expect(fake.closed, isTrue);
    });
  });

  group('DIDL 与 GENA 联动', () {
    test('LastChange 中的元数据可交给 DIDL 解析', () {
      final metadata = buildDidlLite(
        const DidlMetadata(
          title: '稻香',
          artist: '周杰伦',
          resourceUrl: 'http://192.168.1.2:8080/a.mp3',
        ),
      );
      final escaped = escapeXml(metadata);
      final xml =
          '<Event><InstanceID val="0">'
          '<CurrentTrackMetaData val="$escaped"/>'
          '</InstanceID></Event>';
      final change = parseLastChange(xml);
      final items = parseDidlLite(change.currentTrackMetadata);
      expect(items.single.title, '稻香');
      expect(items.single.resourceUrl, 'http://192.168.1.2:8080/a.mp3');
    });
  });
}

class _FakeCallbackServer implements GenaCallbackServer {
  final StreamController<GenaNotifyRequest> _controller =
      StreamController<GenaNotifyRequest>.broadcast();
  bool closed = false;

  @override
  final InternetAddress address = InternetAddress.loopbackIPv4;

  @override
  int port = 12345;

  @override
  Stream<GenaNotifyRequest> get notifications => _controller.stream;

  void push(GenaNotifyRequest request) => _controller.add(request);

  @override
  Future<void> close() async {
    closed = true;
    await _controller.close();
  }
}
