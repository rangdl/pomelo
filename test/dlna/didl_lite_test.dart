import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/dlna/domain/didl_lite.dart';

void main() {
  group('XML 转义', () {
    test('转义特殊字符', () {
      expect(
        escapeXml('<a & "b" \'c\'>'),
        '&lt;a &amp; &quot;b&quot; &apos;c&apos;&gt;',
      );
    });

    test('普通中文与英文保持不变', () {
      expect(escapeXml('晴天 - 周杰伦'), '晴天 - 周杰伦');
    });
  });

  group('时长格式化与解析', () {
    test('格式化 H:MM:SS', () {
      expect(formatUpnpDuration(const Duration(seconds: 65)), '0:01:05');
      expect(
        formatUpnpDuration(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03',
      );
    });

    test('带毫秒时追加三位小数', () {
      expect(
        formatUpnpDuration(const Duration(seconds: 3, milliseconds: 250)),
        '0:00:03.250',
      );
    });

    test('解析常见格式与非法值', () {
      expect(parseUpnpDuration('0:03:20'), const Duration(seconds: 200));
      expect(
        parseUpnpDuration('1:02:03.500'),
        const Duration(hours: 1, minutes: 2, seconds: 3, milliseconds: 500),
      );
      expect(parseUpnpDuration('03:20'), const Duration(seconds: 200));
      expect(parseUpnpDuration('NOT_IMPLEMENTED'), isNull);
      expect(parseUpnpDuration(''), isNull);
      expect(parseUpnpDuration('abc'), isNull);
    });
  });

  group('DIDL-Lite 生成', () {
    test('包含标题、歌手、专辑、封面与 res', () {
      final xml = buildDidlLite(
        const DidlMetadata(
          title: '晴天 & <Demo>',
          artist: '周杰伦',
          album: '叶惠美',
          albumArtUri: 'http://192.168.1.2:8080/cover?id=1&size=2',
          resourceUrl: 'http://192.168.1.2:8080/audio?k=abc',
          mimeType: 'audio/flac',
          sizeBytes: 12345,
          duration: Duration(minutes: 4, seconds: 29),
        ),
      );
      expect(xml, contains('<dc:title>晴天 &amp; &lt;Demo&gt;</dc:title>'));
      expect(xml, contains('<upnp:artist>周杰伦</upnp:artist>'));
      expect(xml, contains('<upnp:album>叶惠美</upnp:album>'));
      expect(
        xml,
        contains(
          '<upnp:albumArtURI>http://192.168.1.2:8080/cover?id=1&amp;size=2</upnp:albumArtURI>',
        ),
      );
      expect(xml, contains('protocolInfo="http-get:*:audio/flac:'));
      expect(xml, contains('size="12345"'));
      expect(xml, contains('duration="0:04:29"'));
      expect(xml, contains('>http://192.168.1.2:8080/audio?k=abc</res>'));
      expect(xml, contains('xmlns:dc="http://purl.org/dc/elements/1.1/"'));
    });

    test('可选字段为空时不输出空标签', () {
      final xml = buildDidlLite(
        const DidlMetadata(
          title: '无元数据',
          resourceUrl: 'http://192.168.1.2/a.mp3',
          artist: '  ',
        ),
      );
      expect(xml, isNot(contains('<upnp:artist>')));
      expect(xml, isNot(contains('<upnp:album>')));
      expect(xml, isNot(contains('size=')));
      expect(xml, isNot(contains('duration=')));
    });

    test('自定义 protocolInfo 被采用', () {
      final xml = buildDidlLite(
        const DidlMetadata(
          title: 't',
          resourceUrl: 'http://x/a.mp3',
          protocolInfo: 'http-get:*:audio/mpeg:*',
        ),
      );
      expect(xml, contains('protocolInfo="http-get:*:audio/mpeg:*"'));
    });
  });

  group('DIDL-Lite 解析', () {
    test('解析 item 字段与 res 属性', () {
      const xml = '''<?xml version="1.0"?>
<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"
 xmlns:dc="http://purl.org/dc/elements/1.1/"
 xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
  <item id="7" parentID="3" restricted="1">
    <dc:title>七里香</dc:title>
    <upnp:artist>周杰伦</upnp:artist>
    <upnp:album>七里香</upnp:album>
    <upnp:albumArtURI>http://192.168.1.2/cover/7</upnp:albumArtURI>
    <upnp:class>object.item.audioItem.musicTrack</upnp:class>
    <res protocolInfo="http-get:*:audio/mpeg:DLNA.ORG_OP=01" size="4096" duration="0:04:59">http://192.168.1.2/a.mp3</res>
  </item>
</DIDL-Lite>''';
      final items = parseDidlLite(xml);
      expect(items, hasLength(1));
      final item = items.single;
      expect(item.id, '7');
      expect(item.parentId, '3');
      expect(item.title, '七里香');
      expect(item.artist, '周杰伦');
      expect(item.album, '七里香');
      expect(item.albumArtUri, 'http://192.168.1.2/cover/7');
      expect(item.resourceUrl, 'http://192.168.1.2/a.mp3');
      expect(item.mimeType, 'audio/mpeg');
      expect(item.protocolInfo, 'http-get:*:audio/mpeg:DLNA.ORG_OP=01');
      expect(item.sizeBytes, 4096);
      expect(item.duration, const Duration(minutes: 4, seconds: 59));
    });

    test('畸形或空 XML 返回空列表', () {
      expect(parseDidlLite(null), isEmpty);
      expect(parseDidlLite(''), isEmpty);
      expect(parseDidlLite('<DIDL-Lite><item>'), isEmpty);
    });
  });
}
