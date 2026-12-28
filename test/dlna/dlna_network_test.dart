import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/data/dlna_network.dart';
import 'package:pomelo/features/dlna/domain/dlna_error.dart';

DlnaNetworkInterface _iface(String name, String ip) =>
    DlnaNetworkInterface(name: name, address: InternetAddress(ip));

void main() {
  group('私有地址与可用性判断', () {
    test('识别 RFC1918 私有网段', () {
      expect(isPrivateIpv4('192.168.1.10'), isTrue);
      expect(isPrivateIpv4('10.0.0.5'), isTrue);
      expect(isPrivateIpv4('172.16.0.1'), isTrue);
      expect(isPrivateIpv4('172.31.255.254'), isTrue);
      expect(isPrivateIpv4('172.32.0.1'), isFalse);
      expect(isPrivateIpv4('8.8.8.8'), isFalse);
      expect(isPrivateIpv4('bad'), isFalse);
    });

    test('链路本地与回环不可用', () {
      expect(isLinkLocalIpv4('169.254.3.4'), isTrue);
      expect(isUsableLanIpv4(InternetAddress('127.0.0.1')), isFalse);
      expect(isUsableLanIpv4(InternetAddress('169.254.1.1')), isFalse);
      expect(isUsableLanIpv4(InternetAddress('192.168.1.2')), isTrue);
      expect(isUsableLanIpv4(InternetAddress('8.8.8.8')), isFalse);
    });
  });

  group('多网卡选择', () {
    test('优先选择物理网卡与 192.168 网段', () {
      final selected = selectPreferredLanInterface([
        _iface('docker0', '172.17.0.1'),
        _iface('eth0', '10.0.0.8'),
        _iface('wlan0', '192.168.1.20'),
        _iface('lo', '127.0.0.1'),
        _iface('veth123', '192.168.1.99'),
      ]);
      expect(selected?.name, 'wlan0');
      expect(selected?.addressText, '192.168.1.20');
    });

    test('没有可用局域网地址时返回 null', () {
      expect(
        selectPreferredLanInterface([
          _iface('lo', '127.0.0.1'),
          _iface('docker0', '172.17.0.1'),
        ]),
        isNull,
      );
      expect(selectPreferredLanInterface([]), isNull);
    });

    test('蜂窝网卡排在局域网网卡之后（即使网段排名更靠前）', () {
      final selected = selectPreferredLanInterface([
        _iface('rmnet_data0', '192.168.1.5'),
        _iface('wlan0', '10.0.0.8'),
      ]);
      expect(selected?.name, 'wlan0');
    });

    test('同优先级按名称稳定排序', () {
      final a = selectPreferredLanInterface([
        _iface('wlan0', '192.168.1.20'),
        _iface('en0', '192.168.1.30'),
      ]);
      final b = selectPreferredLanInterface([
        _iface('en0', '192.168.1.30'),
        _iface('wlan0', '192.168.1.20'),
      ]);
      expect(a?.name, b?.name);
      expect(a?.name, 'en0');
    });

    test('listDlnaNetworkInterfaces 可注入枚举器', () async {
      final list = await listDlnaNetworkInterfaces(
        lister: () async => [_iface('eth0', '192.168.1.5')],
      );
      expect(list, hasLength(1));
      expect(list.single.name, 'eth0');
      expect(list.single.addressText, '192.168.1.5');
    });

    test('pickLocalLanAddress 使用注入枚举器', () async {
      final addr = await pickLocalLanAddress(
        lister: () async => [_iface('eth0', '192.168.5.5')],
      );
      expect(addr?.address, '192.168.5.5');
    });
  });

  group('子网判断', () {
    test('同一 /24 子网', () {
      expect(isSameSubnet('192.168.1.10', '192.168.1.99', 24), isTrue);
      expect(isSameSubnet('192.168.1.10', '192.168.2.99', 24), isFalse);
    });

    test('/16 与非法输入', () {
      expect(isSameSubnet('10.0.1.2', '10.0.200.3', 16), isTrue);
      expect(isSameSubnet('bad', '10.0.0.1', 24), isFalse);
    });
  });

  group('SOAPACTION 头', () {
    test('带引号且包含服务类型与动作名', () {
      expect(
        buildSoapActionHeader(
          'urn:schemas-upnp-org:service:AVTransport:1',
          'Play',
        ),
        '"urn:schemas-upnp-org:service:AVTransport:1#Play"',
      );
      expect(buildSoapActionHeaders('svc', 'Act'), {'SOAPACTION': '"svc#Act"'});
    });
  });

  group('DlnaHttpClient', () {
    late HttpServer server;
    late String baseUrl;
    late List<String> receivedMethods;
    late List<Map<String, String>> receivedHeaders;
    late List<String> receivedBodies;
    var responseStatus = 200;
    var responseBody = 'ok';

    setUp(() async {
      receivedMethods = [];
      receivedHeaders = [];
      receivedBodies = [];
      responseStatus = 200;
      responseBody = 'ok';
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((request) async {
        receivedMethods.add(request.method);
        final headers = <String, String>{};
        request.headers.forEach(
          (k, v) => headers[k.toLowerCase()] = v.join(','),
        );
        if (request.contentLength >= 0) {
          headers['content-length'] = request.contentLength.toString();
        }
        receivedHeaders.add(headers);
        final body = await utf8.decoder.bind(request).join();
        receivedBodies.add(body);
        request.response.statusCode = responseStatus;
        request.response.write(responseBody);
        await request.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('GET 返回响应文本与状态', () async {
      responseBody = '<root/>';
      final client = DlnaHttpClient(timeout: const Duration(seconds: 2));
      final text = await client.getText(Uri.parse('$baseUrl/desc.xml'));
      expect(text, '<root/>');
      expect(receivedMethods, ['GET']);
      client.close();
    });

    test('POST 写入请求体并保留大小写不敏感头', () async {
      final client = DlnaHttpClient(timeout: const Duration(seconds: 2));
      final resp = await client.request(
        method: 'POST',
        uri: Uri.parse('$baseUrl/control'),
        headers: {'SOAPACTION': '"svc#Act"'},
        body: '<x/>',
      );
      expect(resp.isSuccess, isTrue);
      expect(receivedHeaders.single['content-length'], '4');
      expect(receivedHeaders.single['soapaction'], '"svc#Act"');
      expect(receivedBodies.single, '<x/>');
      client.close();
    });

    test('非 2xx 抛 DlnaHttpException', () async {
      responseStatus = 404;
      final client = DlnaHttpClient(timeout: const Duration(seconds: 2));
      await expectLater(
        client.getText(Uri.parse('$baseUrl/missing')),
        throwsA(isA<DlnaHttpException>()),
      );
      client.close();
    });

    test('连接被拒绝映射为设备离线', () async {
      final port = server.port;
      await server.close(force: true);
      final client = DlnaHttpClient(timeout: const Duration(seconds: 2));
      await expectLater(
        client.getText(Uri.parse('http://127.0.0.1:$port/x')),
        throwsA(isA<DlnaDeviceOfflineException>()),
      );
      client.close();
    });

    test('服务端不响应时映射为超时', () async {
      final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final completer = Completer<void>();
      slow.listen((request) async {
        await completer.future;
      });
      final client = DlnaHttpClient(timeout: const Duration(milliseconds: 200));
      await expectLater(
        client.getText(Uri.parse('http://127.0.0.1:${slow.port}/slow')),
        throwsA(isA<DlnaTimeoutException>()),
      );
      client.close();
      completer.complete();
      await slow.close(force: true);
    });

    test('createDlnaHttpClient 应用超时与证书选项', () {
      final client = createDlnaHttpClient(
        timeout: const Duration(seconds: 3),
        allowInvalidCertificate: true,
      );
      expect(client.connectionTimeout, const Duration(seconds: 3));
      expect(client.idleTimeout, const Duration(seconds: 3));
      client.close();
      final strict = createDlnaHttpClient();
      expect(strict.connectionTimeout, const Duration(seconds: 5));
      strict.close();
    });
  });
}
