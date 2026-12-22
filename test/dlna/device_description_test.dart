import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/data/device_description.dart';
import 'package:pomelo/features/dlna/data/dlna_network.dart';
import 'package:pomelo/features/dlna/domain/dlna_device.dart';
import 'package:pomelo/features/dlna/domain/dlna_error.dart';

const _deviceXml = '''<?xml version="1.0" encoding="utf-8"?>
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
    <friendlyName>客厅电视</friendlyName>
    <manufacturer>Acme</manufacturer>
    <modelName>TV-100</modelName>
    <UDN>uuid:test-renderer-1</UDN>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
        <controlURL>/upnp/control/AVTransport1</controlURL>
        <eventSubURL>/upnp/event/AVTransport1</eventSubURL>
        <SCPDURL>/AVTransport1.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>
        <controlURL>upnp/control/RenderingControl1</controlURL>
        <eventSubURL>../event/RenderingControl1</eventSubURL>
        <SCPDURL>RenderingControl1.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
        <controlURL>http://192.168.1.20:49152/cm/control</controlURL>
        <eventSubURL></eventSubURL>
        <SCPDURL>/cm.xml</SCPDURL>
      </service>
    </serviceList>
  </device>
</root>''';

const _scpdXml = '''<?xml version="1.0"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <actionList>
    <action>
      <name>SetAVTransportURI</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
          <relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURI</name>
          <direction>in</direction>
          <relatedStateVariable>AVTransportURI</relatedStateVariable>
        </argument>
        <argument>
          <name>CurrentURIMetaData</name>
          <direction>in</direction>
          <relatedStateVariable>AVTransportURIMetaData</relatedStateVariable>
        </argument>
      </argumentList>
    </action>
    <action>
      <name>GetTransportInfo</name>
      <argumentList>
        <argument>
          <name>InstanceID</name>
          <direction>in</direction>
        </argument>
        <argument>
          <name>CurrentTransportState</name>
          <direction>out</direction>
        </argument>
        <argument>
          <name>CurrentTransportStatus</name>
          <direction>out</direction>
        </argument>
        <argument>
          <name>CurrentSpeed</name>
          <direction>out</direction>
        </argument>
      </argumentList>
    </action>
  </actionList>
  <serviceStateTable>
    <stateVariable sendEvents="no"><name>TransportState</name></stateVariable>
    <stateVariable sendEvents="yes"><name>LastChange</name></stateVariable>
  </serviceStateTable>
</scpd>''';

void main() {
  group('URL 绝对化解析', () {
    test('绝对与根相对、相对路径', () {
      expect(
        resolveDlnaUrl(
          'http://192.168.1.2:80/desc/device.xml',
          '/upnp/control',
        ),
        'http://192.168.1.2/upnp/control',
      );
      expect(
        resolveDlnaUrl('http://192.168.1.2:80/desc/device.xml', 'control/x'),
        'http://192.168.1.2/desc/control/x',
      );
      expect(
        resolveDlnaUrl('http://192.168.1.2:80/a/b/device.xml', '../event/x'),
        'http://192.168.1.2/a/event/x',
      );
      expect(
        resolveDlnaUrl('http://base/x', 'http://other/y'),
        'http://other/y',
      );
      expect(resolveDlnaUrl('http://base/x', ''), isNull);
      expect(resolveDlnaUrl('http://base/x', null), isNull);
      expect(resolveDlnaUrl('not-a-url', '/path'), isNull);
    });
  });

  group('设备描述解析', () {
    test('解析基本信息与服务列表', () {
      final device = parseDeviceDescription(
        _deviceXml,
        location: 'http://192.168.1.20:49152/desc/device.xml',
      );
      expect(device.friendlyName, '客厅电视');
      expect(device.udn, 'uuid:test-renderer-1');
      expect(device.deviceType, DlnaDeviceType.mediaRenderer);
      expect(device.isMediaRenderer, isTrue);
      expect(device.manufacturer, 'Acme');
      expect(device.modelName, 'TV-100');
      expect(device.location, 'http://192.168.1.20:49152/desc/device.xml');
      expect(device.host, '192.168.1.20');
      expect(device.port, 49152);
      expect(device.services, hasLength(3));

      final av = device.avTransport!;
      expect(av.serviceType, DlnaServiceType.avTransport);
      expect(av.shortType, 'AVTransport');
      expect(
        av.controlUrl,
        'http://192.168.1.20:49152/upnp/control/AVTransport1',
      );
      expect(
        av.eventSubUrl,
        'http://192.168.1.20:49152/upnp/event/AVTransport1',
      );
      expect(av.scpdUrl, 'http://192.168.1.20:49152/AVTransport1.xml');

      final rc = device.renderingControl!;
      expect(
        rc.controlUrl,
        'http://192.168.1.20:49152/desc/upnp/control/RenderingControl1',
      );
      expect(
        rc.eventSubUrl,
        'http://192.168.1.20:49152/event/RenderingControl1',
      );
      expect(
        rc.scpdUrl,
        'http://192.168.1.20:49152/desc/RenderingControl1.xml',
      );

      final cm = device.findService(DlnaServiceType.connectionManager)!;
      expect(cm.controlUrl, 'http://192.168.1.20:49152/cm/control');
      expect(cm.eventSubUrl, isNull);
    });

    test('匹配服务家族时忽略版本号', () {
      const xml = '''<root><device>
        <friendlyName>新版</friendlyName>
        <UDN>uuid:v2</UDN>
        <deviceType>urn:schemas-upnp-org:device:MediaRenderer:2</deviceType>
        <serviceList><service>
          <serviceType>urn:schemas-upnp-org:service:AVTransport:2</serviceType>
          <serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>
          <controlURL>/avc</controlURL>
        </service></serviceList>
      </device></root>''';
      final device = parseDeviceDescription(
        xml,
        location: 'http://1.1.1.1/d.xml',
      );
      expect(device.isMediaRenderer, isTrue);
      final av = device.findService(DlnaServiceType.avTransport)!;
      expect(av.serviceType, endsWith('AVTransport:2'));
      expect(av.eventSubUrl, isNull);
      expect(av.scpdUrl, isNull);
    });

    test('畸形 XML 或缺 device 节点抛 DlnaParseException', () {
      expect(
        () => parseDeviceDescription('<root>', location: 'http://x/d'),
        throwsA(isA<DlnaParseException>()),
      );
      expect(
        () => parseDeviceDescription('<root/>', location: 'http://x/d'),
        throwsA(isA<DlnaParseException>()),
      );
    });

    test('DeviceDescriptionClient 通过 HTTP 获取描述', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.write(_deviceXml);
        await request.response.close();
      });
      final client = DeviceDescriptionClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      final device = await client.fetchDeviceDescription(
        'http://127.0.0.1:${server.port}/desc/device.xml',
      );
      expect(device.friendlyName, '客厅电视');
      expect(
        device.avTransport!.controlUrl,
        endsWith('/upnp/control/AVTransport1'),
      );
      client.close();
      await server.close(force: true);
    });

    test('DeviceDescriptionClient 拉取 SCPD', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.write(_scpdXml);
        await request.response.close();
      });
      final client = DeviceDescriptionClient(
        httpClient: DlnaHttpClient(timeout: const Duration(seconds: 2)),
      );
      final scpd = await client.fetchScpd(
        'http://127.0.0.1:${server.port}/AVTransport1.xml',
      );
      expect(scpd.supports('SetAVTransportURI'), isTrue);
      expect(scpd.actions, hasLength(2));
      client.close();
      await server.close(force: true);
    });
  });

  group('SCPD 解析', () {
    test('解析动作、输入输出参数与状态变量', () {
      final scpd = parseScpd(_scpdXml);
      expect(scpd.actions.map((a) => a.name), [
        'SetAVTransportURI',
        'GetTransportInfo',
      ]);
      final setUri = scpd.findAction('SetAVTransportURI')!;
      expect(setUri.inputArguments, [
        'InstanceID',
        'CurrentURI',
        'CurrentURIMetaData',
      ]);
      expect(setUri.outputArguments, isEmpty);
      expect(setUri.hasInput('CurrentURI'), isTrue);
      expect(setUri.hasInput('Missing'), isFalse);
      final info = scpd.findAction('GetTransportInfo')!;
      expect(info.outputArguments, [
        'CurrentTransportState',
        'CurrentTransportStatus',
        'CurrentSpeed',
      ]);
      expect(scpd.stateVariables, ['TransportState', 'LastChange']);
      expect(scpd.supports('Play'), isFalse);
      expect(scpd.findAction('Play'), isNull);
    });

    test('畸形 SCPD 抛 DlnaParseException', () {
      expect(() => parseScpd('<scpd>'), throwsA(isA<DlnaParseException>()));
    });
  });

  group('设备模型辅助', () {
    test('DlnaDeviceType 判断 MediaRenderer 家族', () {
      expect(
        DlnaDeviceType.isMediaRenderer(DlnaDeviceType.mediaRenderer),
        isTrue,
      );
      expect(
        DlnaDeviceType.isMediaRenderer(
          'urn:schemas-upnp-org:device:MediaRenderer:2',
        ),
        isTrue,
      );
      expect(
        DlnaDeviceType.isMediaRenderer(DlnaDeviceType.mediaServer),
        isFalse,
      );
      expect(DlnaDeviceType.isMediaRenderer(null), isFalse);
    });

    test('DlnaDevice copyWith 与相等性', () {
      const device = DlnaDevice(
        udn: 'uuid:1',
        friendlyName: 'A',
        deviceType: DlnaDeviceType.mediaRenderer,
        location: 'http://1.2.3.4/d.xml',
      );
      final offline = device.copyWith(available: false);
      expect(device.available, isTrue);
      expect(offline.available, isFalse);
      expect(offline.udn, device.udn);
      expect(offline, isNot(device));
      expect(device, device.copyWith());
    });

    test('DlnaService 相等性与 toString', () {
      const a = DlnaService(
        serviceType: DlnaServiceType.avTransport,
        serviceId: 'id',
        controlUrl: 'http://x/c',
      );
      const b = DlnaService(
        serviceType: DlnaServiceType.avTransport,
        serviceId: 'id',
        controlUrl: 'http://x/c',
      );
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a.toString(), contains('AVTransport'));
    });
  });
}
