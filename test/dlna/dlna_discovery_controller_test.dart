import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/application/dlna_discovery_controller.dart';
import 'package:pomelo/features/dlna/data/device_description.dart';
import 'package:pomelo/features/dlna/data/dlna_network.dart';
import 'package:pomelo/features/dlna/data/ssdp_client.dart';

const _rendererXml = '''<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>客厅电视</friendlyName>
    <UDN>uuid:tv-1</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <controlURL>/upnp/control/AVTransport1</controlURL>
        <eventSubURL>/upnp/event/AVTransport1</eventSubURL>
        <SCPDURL>/AVTransport1.xml</SCPDURL>
      </service>
    </serviceList>
  </device>
</root>''';

const _noAvTransportXml = '''<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>无传输服务设备</friendlyName>
    <UDN>uuid:no-avt</UDN>
  </device>
</root>''';

class _RecordingSsdp extends SsdpClient {
  _RecordingSsdp()
    : super(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async =>
            throw StateError('unused'),
      );

  int searchCalls = 0;

  @override
  Future<List<SsdpSearchResult>> search({
    Duration timeout = const Duration(seconds: 3),
    int mxSeconds = 2,
    String? searchTargetOverride,
    InternetAddress? bindAddress,
  }) async {
    searchCalls++;
    return const [];
  }
}

class _GatedNotifySocket implements SsdpSocket {
  bool closed = false;

  @override
  Stream<SsdpDatagram> get datagrams => const Stream<SsdpDatagram>.empty();

  @override
  void send(List<int> data, InternetAddress address, int port) {}

  @override
  void joinMulticast(InternetAddress group, {NetworkInterface? interface}) {}

  @override
  void close() {
    closed = true;
  }
}

class _GatedListenSsdp extends SsdpClient {
  _GatedListenSsdp(this.listenGate)
    : super(
        socketFactory: ({InternetAddress? bindAddress, int port = 0}) async =>
            throw StateError('unused'),
      );

  final Completer<void> listenGate;
  int listenCalls = 0;
  _GatedNotifySocket? socket;

  @override
  Future<SsdpNotifySubscription> listen({
    void Function(SsdpSearchResult result)? onAlive,
    void Function(String udn)? onByeBye,
    NetworkInterface? multicastInterface,
    bool joinMulticastGroup = true,
  }) async {
    listenCalls++;
    await listenGate.future;
    final s = _GatedNotifySocket();
    socket = s;
    return SsdpNotifySubscription(
      s,
      const Stream<SsdpDatagram>.empty().listen((_) {}),
    );
  }
}

class _FakeSocket implements SsdpSocket {
  final StreamController<SsdpDatagram> _controller =
      StreamController<SsdpDatagram>.broadcast();
  void Function(List<int> data, InternetAddress address, int port)? onSend;
  bool closed = false;

  @override
  Stream<SsdpDatagram> get datagrams => _controller.stream;

  @override
  void send(List<int> data, InternetAddress address, int port) {
    onSend?.call(data, address, port);
  }

  @override
  void joinMulticast(InternetAddress group, {NetworkInterface? interface}) {}

  @override
  void close() {
    closed = true;
    if (!_controller.isClosed) _controller.close();
  }

  void emit(String text) {
    if (_controller.isClosed) return;
    _controller.add(
      SsdpDatagram(
        data: utf8.encode(text),
        address: InternetAddress('192.168.1.10'),
        port: 1900,
      ),
    );
  }
}

void main() {
  late HttpServer server;
  late String base;
  var tvXmlRequests = 0;

  setUp(() async {
    tvXmlRequests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final res = req.response;
      switch (req.uri.path) {
        case '/tv.xml':
          tvXmlRequests++;
          res.headers.contentType = ContentType('text', 'xml');
          res.add(utf8.encode(_rendererXml));
        case '/noavt.xml':
          res.headers.contentType = ContentType('text', 'xml');
          res.add(utf8.encode(_noAvTransportXml));
        default:
          res.statusCode = HttpStatus.notFound;
      }
      await res.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  ProviderContainer containerWith(_FakeSocket socket) {
    final ssdp = SsdpClient(
      socketFactory: ({InternetAddress? bindAddress, int port = 0}) async {
        socket.onSend = (data, address, port) {
          final text = utf8.decode(data);
          if (!text.startsWith('M-SEARCH')) return;
          socket.emit(
            'HTTP/1.1 200 OK\r\n'
            'LOCATION: $base/tv.xml\r\n'
            'USN: uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'CACHE-CONTROL: max-age=1800\r\n\r\n',
          );
          socket.emit(
            'HTTP/1.1 200 OK\r\n'
            'LOCATION: $base/noavt.xml\r\n'
            'USN: uuid:no-avt::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'CACHE-CONTROL: max-age=1800\r\n\r\n',
          );
        };
        return socket;
      },
    );
    return ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            descriptionClient: DeviceDescriptionClient(
              httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
            ),
            networkLister: () async => const [],
          ),
        ),
      ],
    );
  }

  test('scan 在 dispose 后不再发起搜索', () async {
    final gate = Completer<List<DlnaNetworkInterface>>();
    final ssdp = _RecordingSsdp();
    final container = ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            networkLister: () => gate.future,
          ),
        ),
      ],
    );
    container.listen(dlnaDiscoveryProvider, (_, _) {});
    final notifier = container.read(dlnaDiscoveryProvider.notifier);
    final scanFuture = notifier.scan(timeout: const Duration(milliseconds: 10));
    container.dispose();
    gate.complete(const []);
    await scanFuture;
    expect(ssdp.searchCalls, 0);
  });

  test('startListening 在 dispose 后取消刚建出的监听 socket', () async {
    final gate = Completer<void>();
    final ssdp = _GatedListenSsdp(gate);
    final container = ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            networkLister: () async => const [],
          ),
        ),
      ],
    );
    container.listen(dlnaDiscoveryProvider, (_, _) {});
    final notifier = container.read(dlnaDiscoveryProvider.notifier);
    final listenFuture = notifier.startListening();
    // 等 _pickInterface 完成、进入 _ssdp.listen。
    for (var i = 0; i < 10 && ssdp.listenCalls == 0; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(ssdp.listenCalls, 1);
    container.dispose();
    gate.complete();
    await listenFuture;
    expect(ssdp.socket?.closed, isTrue);
  });

  test('同一 LOCATION 在缓存有效期内不重复拉描述', () async {
    final ssdp = SsdpClient(
      socketFactory: ({InternetAddress? bindAddress, int port = 0}) async {
        final socket = _FakeSocket();
        socket.onSend = (data, address, port) {
          final text = utf8.decode(data);
          if (!text.startsWith('M-SEARCH')) return;
          socket.emit(
            'HTTP/1.1 200 OK\r\n'
            'LOCATION: $base/tv.xml\r\n'
            'USN: uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
            'CACHE-CONTROL: max-age=1800\r\n\r\n',
          );
        };
        return socket;
      },
    );
    final container = ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            descriptionClient: DeviceDescriptionClient(
              httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
            ),
            networkLister: () async => const [],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(dlnaDiscoveryProvider, (_, _) {});
    addTearDown(sub.close);
    final notifier = container.read(dlnaDiscoveryProvider.notifier);
    await notifier.scan(timeout: const Duration(milliseconds: 100));
    expect(tvXmlRequests, 1);
    expect(container.read(dlnaDiscoveryProvider).devices, hasLength(1));
    await notifier.scan(timeout: const Duration(milliseconds: 100));
    expect(tvXmlRequests, 1, reason: '缓存期内不应重复拉同一设备描述');
    expect(container.read(dlnaDiscoveryProvider).devices, hasLength(1));
  });

  test('scan 用 ssdp:all 搜，非 MediaRenderer ST 的响应也会拉描述后再筛选', () async {
    final socket = _FakeSocket();
    final ssdp = SsdpClient(
      socketFactory: ({InternetAddress? bindAddress, int port = 0}) async {
        socket.onSend = (data, address, port) {
          final text = utf8.decode(data);
          if (!text.startsWith('M-SEARCH')) return;
          expect(text, contains('ST: ssdp:all'));
          socket.emit(
            'HTTP/1.1 200 OK\r\n'
            'LOCATION: $base/tv.xml\r\n'
            'USN: uuid:tv-1::upnp:rootdevice\r\n'
            'ST: upnp:rootdevice\r\n'
            'CACHE-CONTROL: max-age=1800\r\n\r\n',
          );
        };
        return socket;
      },
    );
    final container = ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            descriptionClient: DeviceDescriptionClient(
              httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
            ),
            networkLister: () async => const [],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(dlnaDiscoveryProvider, (_, _) {});
    addTearDown(sub.close);
    await container
        .read(dlnaDiscoveryProvider.notifier)
        .scan(timeout: const Duration(milliseconds: 100));
    final state = container.read(dlnaDiscoveryProvider);
    expect(state.devices, hasLength(1));
    expect(state.devices.single.friendlyName, '客厅电视');
  });

  test('scan 拉取设备描述，只保留带 AVTransport 的 MediaRenderer', () async {
    final socket = _FakeSocket();
    final container = containerWith(socket);
    addTearDown(container.dispose);
    final sub = container.listen(dlnaDiscoveryProvider, (_, _) {});
    addTearDown(sub.close);
    final notifier = container.read(dlnaDiscoveryProvider.notifier);
    await notifier.scan(timeout: const Duration(milliseconds: 100));
    final state = container.read(dlnaDiscoveryProvider);
    expect(state.scanning, isFalse);
    expect(state.devices, hasLength(1));
    expect(state.devices.single.udn, 'uuid:tv-1');
    expect(state.devices.single.friendlyName, '客厅电视');
    expect(state.devices.single.avTransport, isNotNull);
    expect(state.devices.single.available, isTrue);
  });

  test('监听 NOTIFY：alive 上线、byebye 标记不可用', () async {
    final socket = _FakeSocket();
    final container = containerWith(socket);
    addTearDown(container.dispose);
    final sub = container.listen(dlnaDiscoveryProvider, (_, _) {});
    addTearDown(sub.close);
    final notifier = container.read(dlnaDiscoveryProvider.notifier);
    await notifier.startListening();
    expect(notifier.listening, isTrue);

    socket.emit(
      'NOTIFY * HTTP/1.1\r\n'
      'NT: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
      'NTS: ssdp:alive\r\n'
      'LOCATION: $base/tv.xml\r\n'
      'USN: uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
      'CACHE-CONTROL: max-age=1800\r\n\r\n',
    );
    // 等待异步描述拉取完成。
    for (var i = 0; i < 50; i++) {
      if (container.read(dlnaDiscoveryProvider).devices.isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(container.read(dlnaDiscoveryProvider).devices, hasLength(1));

    socket.emit(
      'NOTIFY * HTTP/1.1\r\n'
      'NT: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
      'NTS: ssdp:byebye\r\n'
      'USN: uuid:tv-1::urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final after = container.read(dlnaDiscoveryProvider).devices.single;
    expect(after.available, isFalse);

    await notifier.stopListening();
    expect(notifier.listening, isFalse);
    expect(socket.closed, isTrue);
  });

  test('SSDP 搜索抛错时记录错误且不抛给调用方', () async {
    final ssdp = SsdpClient(
      socketFactory: ({InternetAddress? bindAddress, int port = 0}) async =>
          throw const SocketException('network down'),
    );
    final container = ProviderContainer(
      overrides: [
        dlnaDiscoveryProvider.overrideWith(
          () => DlnaDiscoveryController(
            ssdpClient: ssdp,
            networkLister: () async => const [],
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(dlnaDiscoveryProvider, (_, _) {});
    addTearDown(sub.close);
    await container
        .read(dlnaDiscoveryProvider.notifier)
        .scan(timeout: const Duration(milliseconds: 10));
    final state = container.read(dlnaDiscoveryProvider);
    expect(state.scanning, isFalse);
    expect(state.devices, isEmpty);
    expect(state.error, isNotNull);
  });
}
