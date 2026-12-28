import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/data/ssdp_client.dart';

void main() {
  group('SSDP 响应解析', () {
    test('解析标准 200 OK 响应', () {
      const raw =
          'HTTP/1.1 200 OK\r\n'
          'CACHE-CONTROL: max-age=1800\r\n'
          'DATE: Mon, 01 Jan 2024 00:00:00 GMT\r\n'
          'EXT:\r\n'
          'LOCATION: http://192.168.1.20:49152/description.xml\r\n'
          'SERVER: Linux/5.0 UPnP/1.0 Test/1.0\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'USN: uuid:device-1::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          '\r\n';
      final msg = parseSsdpMessage(raw);
      expect(msg.type, SsdpMessageType.response);
      expect(msg.header('ext'), '');
      final result = parseSsdpSearchResponse(raw)!;
      expect(
        result.location.toString(),
        'http://192.168.1.20:49152/description.xml',
      );
      expect(result.udn, 'uuid:device-1');
      expect(result.st, 'urn:schemas-upnp-org:device:MediaRenderer:1');
      expect(result.maxAgeSeconds, 1800);
      expect(result.ext, isTrue);
      expect(result.isMediaRenderer, isTrue);
    });

    test('识别 M-SEARCH 请求与 NOTIFY', () {
      const search =
          'M-SEARCH * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 2\r\n'
          'ST: ssdp:all\r\n\r\n';
      final req = parseSsdpMessage(search);
      expect(req.type, SsdpMessageType.request);
      expect(req.isSearchRequest, isTrue);
      expect(req.method, 'M-SEARCH');

      const notify =
          'NOTIFY * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'NT: upnp:rootdevice\r\n'
          'NTS: ssdp:alive\r\n'
          'USN: uuid:abc::upnp:rootdevice\r\n'
          'LOCATION: http://192.168.1.30:8080/d.xml\r\n'
          'CACHE-CONTROL: max-age=100\r\n\r\n';
      final n = parseSsdpMessage(notify);
      expect(n.type, SsdpMessageType.notify);
      expect(n.isAliveNotify, isTrue);
      expect(n.header('nt'), 'upnp:rootdevice');
      final result = parseSsdpSearchResponse(notify)!;
      expect(result.udn, 'uuid:abc');
      expect(result.st, 'upnp:rootdevice');
      expect(result.maxAgeSeconds, 100);
      expect(result.isMediaRenderer, isFalse);
    });

    test('解析 ssdp:byebye', () {
      const raw =
          'NOTIFY * HTTP/1.1\r\n'
          'NT: upnp:rootdevice\r\n'
          'NTS: ssdp:byebye\r\n'
          'USN: uuid:gone::upnp:rootdevice\r\n\r\n';
      final n = parseSsdpMessage(raw);
      expect(n.isByeByeNotify, isTrue);
      expect(n.isAliveNotify, isFalse);
    });

    test('缺少 LOCATION/USN/ST 或地址非法返回 null', () {
      expect(
        parseSsdpSearchResponse(
          'HTTP/1.1 200 OK\r\nUSN: uuid:a\r\nST: x\r\n\r\n',
        ),
        isNull,
      );
      expect(
        parseSsdpSearchResponse(
          'HTTP/1.1 200 OK\r\nLOCATION: http://1.2.3.4/d\r\nST: x\r\n\r\n',
        ),
        isNull,
      );
      expect(
        parseSsdpSearchResponse(
          'HTTP/1.1 200 OK\r\nLOCATION: http://1.2.3.4/d\r\nUSN: uuid:a\r\n\r\n',
        ),
        isNull,
      );
      expect(
        parseSsdpSearchResponse(
          'HTTP/1.1 200 OK\r\nLOCATION: not-a-url\r\nUSN: uuid:a\r\nST: x\r\n\r\n',
        ),
        isNull,
      );
    });

    test('CACHE-CONTROL 缺失或非法时回退 1800 秒', () {
      expect(parseSsdpMaxAge(null), 1800);
      expect(parseSsdpMaxAge('public'), 1800);
      expect(parseSsdpMaxAge('max-age = 120'), 120);
    });

    test('空消息归为 unknown', () {
      final msg = parseSsdpMessage('');
      expect(msg.type, SsdpMessageType.unknown);
      expect(parseSsdpSearchResponse(''), isNull);
    });
  });

  group('M-SEARCH 请求构造', () {
    test('包含 HOST/MAN/MX/ST', () {
      final request = buildMSearchRequest(mxSeconds: 3);
      expect(request, startsWith('M-SEARCH * HTTP/1.1\r\n'));
      expect(request, contains('HOST: 239.255.255.250:1900\r\n'));
      expect(request, contains('MAN: "ssdp:discover"\r\n'));
      expect(request, contains('MX: 3\r\n'));
      expect(
        request,
        contains('ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'),
      );
    });

    test('MX 被限制在 1-5 秒', () {
      expect(buildMSearchRequest(mxSeconds: 0), contains('MX: 1\r\n'));
      expect(buildMSearchRequest(mxSeconds: 99), contains('MX: 5\r\n'));
    });

    test('可自定义 ST', () {
      final request = buildMSearchRequest(searchTarget: 'ssdp:all');
      expect(request, contains('ST: ssdp:all\r\n'));
    });
  });

  group('SsdpClient 搜索（注入假 socket）', () {
    late FakeSsdpSocket socket;
    late SsdpClient client;

    setUp(() {
      socket = FakeSsdpSocket();
      client = SsdpClient(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async =>
            socket,
      );
    });

    tearDown(() => socket.close());

    test('发送 M-SEARCH 并按 UDN 去重收集响应', () async {
      socket.onSend = (data, address, port) {
        expect(address.address, '239.255.255.250');
        expect(port, 1900);
        final requests = utf8.decode(data);
        expect(requests, contains('M-SEARCH'));
        socket.emit(
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10:1000/desc.xml\r\n'
          'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'CACHE-CONTROL: max-age=60\r\nEXT:\r\n\r\n',
        );
        socket.emit(
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10:1000/desc.xml\r\n'
          'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'CACHE-CONTROL: max-age=120\r\nEXT:\r\n\r\n',
        );
        socket.emit(
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.11:2000/desc.xml\r\n'
          'USN: uuid:b::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'CACHE-CONTROL: max-age=60\r\n\r\n',
        );
      };
      final results = await client.search(
        timeout: const Duration(milliseconds: 80),
      );
      expect(results, hasLength(2));
      final map = {for (final r in results) r.udn: r};
      expect(map['uuid:a']!.maxAgeSeconds, 120);
      expect(map['uuid:b']!.location.port, 2000);
      expect(socket.closed, isTrue);
    });

    test('指定网卡地址绑定失败时回退通配地址', () async {
      final socket = FakeSsdpSocket();
      var calls = 0;
      final client = SsdpClient(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async {
          calls++;
          if (bindAddress != null) {
            throw const SocketException('cannot assign requested address');
          }
          return socket;
        },
      );
      socket.onSend = (data, address, port) {
        socket.emit(
          'HTTP/1.1 200 OK\r\n'
          'LOCATION: http://192.168.1.10:1000/desc.xml\r\n'
          'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n',
        );
      };
      final results = await client.search(
        timeout: const Duration(milliseconds: 60),
        bindAddress: InternetAddress('192.168.1.99'),
      );
      expect(calls, 2);
      expect(results, hasLength(1));
    });

    test('过滤非目标 ST 的响应', () async {
      socket.onSend = (data, address, port) {
        socket.emit(
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10:1000/desc.xml\r\n'
          'USN: uuid:srv::urn:schemas-upnp-org:device:MediaServer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaServer:1\r\n\r\n',
        );
      };
      final results = await client.search(
        timeout: const Duration(milliseconds: 60),
      );
      expect(results, isEmpty);
    });
  });

  group('SsdpClient 监听 NOTIFY', () {
    test('listen 绑通配地址（绑网卡单播地址收不到组播包）', () async {
      final socket = FakeSsdpSocket();
      InternetAddress? boundAddress;
      final client = SsdpClient(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async {
          boundAddress = bindAddress;
          expect(port, ssdpPort);
          return socket;
        },
      );
      final sub = await client.listen();
      expect(boundAddress, InternetAddress.anyIPv4);
      await sub.cancel();
    });

    test('分发 alive 与 byebye', () async {
      final socket = FakeSsdpSocket();
      final client = SsdpClient(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async =>
            socket,
      );
      final alive = <String>[];
      final bye = <String>[];
      final sub = await client.listen(
        onAlive: (result) => alive.add(result.udn),
        onByeBye: bye.add,
      );
      expect(socket.joinedGroup, '239.255.255.250');
      socket.emit(
        'NOTIFY * HTTP/1.1\r\nNTS: ssdp:alive\r\n'
        'NT: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
        'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
        'LOCATION: http://192.168.1.10:1000/desc.xml\r\n'
        'CACHE-CONTROL: max-age=60\r\n\r\n',
      );
      socket.emit(
        'NOTIFY * HTTP/1.1\r\nNTS: ssdp:byebye\r\n'
        'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(alive, ['uuid:a']);
      expect(bye, ['uuid:a']);
      await sub.cancel();
      expect(socket.closed, isTrue);
    });
  });

  group('SsdpDeviceTracker 过期与重新发现', () {
    test('max-age 到期后过期，重新 upsert 恢复', () {
      var now = DateTime(2024, 1, 1, 12, 0, 0);
      final tracker = SsdpDeviceTracker(clock: () => now);
      const raw =
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10/d.xml\r\n'
          'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'CACHE-CONTROL: max-age=30\r\n\r\n';
      final result = parseSsdpSearchResponse(raw, receivedAt: now)!;
      tracker.upsert(result);
      expect(tracker.isActive('uuid:a'), isTrue);
      expect(tracker.activeUdns, ['uuid:a']);

      now = now.add(const Duration(seconds: 31));
      expect(tracker.isActive('uuid:a'), isFalse);
      expect(tracker.pruneExpired(), ['uuid:a']);
      expect(tracker.activeUdns, isEmpty);

      final refreshed = parseSsdpSearchResponse(raw, receivedAt: now)!;
      tracker.upsert(refreshed);
      expect(tracker.isActive('uuid:a'), isTrue);
      expect(tracker.latest('uuid:a'), same(refreshed));
    });

    test('byebye 立即移除（兼容完整 USN 输入）', () {
      final tracker = SsdpDeviceTracker();
      const raw =
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10/d.xml\r\n'
          'USN: uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          'CACHE-CONTROL: max-age=300\r\n\r\n';
      tracker.upsert(parseSsdpSearchResponse(raw)!);
      tracker.markByeBye('uuid:a::urn:schemas-upnp-org:device:MediaRenderer:1');
      expect(tracker.isActive('uuid:a'), isFalse);
    });

    test('clear 清空全部', () {
      final tracker = SsdpDeviceTracker();
      const raw =
          'HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.10/d.xml\r\n'
          'USN: uuid:a\r\nST: x\r\nCACHE-CONTROL: max-age=300\r\n\r\n';
      tracker.upsert(parseSsdpSearchResponse(raw)!);
      tracker.clear();
      expect(tracker.activeUdns, isEmpty);
    });
  });
}

/// 可注入的假 SSDP socket。
class FakeSsdpSocket implements SsdpSocket {
  final StreamController<SsdpDatagram> _controller =
      StreamController<SsdpDatagram>.broadcast();
  void Function(List<int> data, InternetAddress address, int port)? onSend;
  String? joinedGroup;
  bool closed = false;

  @override
  Stream<SsdpDatagram> get datagrams => _controller.stream;

  @override
  void send(List<int> data, InternetAddress address, int port) {
    onSend?.call(data, address, port);
  }

  @override
  void joinMulticast(InternetAddress group, {NetworkInterface? interface}) {
    joinedGroup = group.address;
  }

  void emit(String text) {
    _controller.add(
      SsdpDatagram(
        data: utf8.encode(text),
        address: InternetAddress('192.168.1.10'),
        port: 1900,
      ),
    );
  }

  @override
  void close() {
    closed = true;
    if (!_controller.isClosed) _controller.close();
  }
}
