/// DIDL-Lite 元数据生成与解析。
///
/// DLNA 渲染器通过 `SetAVTransportURI` 的 `CurrentURIMetaData` 认识曲目，
/// 内容是一段 DIDL-Lite XML。这里只覆盖音频投送需要的字段：
/// `dc:title`、`upnp:artist`、`upnp:album`、`upnp:albumArtURI`、
/// `upnp:class` 与 `res`（含 `protocolInfo` / `size` / `duration`）。
library;

import 'package:xml/xml.dart';

/// DIDL-Lite 命名空间常量。
class DidlNamespace {
  DidlNamespace._();

  static const String didl = 'urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/';
  static const String dc = 'http://purl.org/dc/elements/1.1/';
  static const String upnp = 'urn:schemas-upnp-org:metadata-1-0/upnp/';
  static const String dlna = 'urn:schemas-dlna-org:metadata-1-0/';
}

/// 一条可投送的媒体元数据。
class DidlMetadata {
  const DidlMetadata({
    required this.title,
    required this.resourceUrl,
    this.id = '1',
    this.parentId = '0',
    this.artist,
    this.album,
    this.albumArtUri,
    this.mimeType = 'audio/mpeg',
    this.sizeBytes,
    this.duration,
    this.protocolInfo,
    this.upnpClass = 'object.item.audioItem.musicTrack',
  });

  /// 曲目标题（`dc:title`）。
  final String title;

  /// 媒体资源地址（`res` 文本），通常是本地代理的局域网 URL。
  final String resourceUrl;

  final String id;
  final String parentId;
  final String? artist;
  final String? album;
  final String? albumArtUri;

  /// 音频 MIME 类型，用于拼 `protocolInfo`。
  final String mimeType;

  /// 文件字节数（可选）。
  final int? sizeBytes;

  /// 时长（可选），格式化为 `H:MM:SS`。
  final Duration? duration;

  /// 自定义 `protocolInfo`；为空时按 `http-get:*:<mimeType>:*` 生成。
  final String? protocolInfo;

  final String upnpClass;
}

/// 解析出来的 DIDL-Lite 条目。
class DidlItem {
  const DidlItem({
    required this.id,
    required this.title,
    this.parentId,
    this.artist,
    this.album,
    this.albumArtUri,
    this.upnpClass,
    this.resourceUrl,
    this.mimeType,
    this.protocolInfo,
    this.sizeBytes,
    this.duration,
  });

  final String id;
  final String title;
  final String? parentId;
  final String? artist;
  final String? album;
  final String? albumArtUri;
  final String? upnpClass;
  final String? resourceUrl;
  final String? mimeType;
  final String? protocolInfo;
  final int? sizeBytes;
  final Duration? duration;
}

/// 把文本转义为可放进 XML 文本节点的内容。
String escapeXml(String value) {
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    switch (rune) {
      case 0x26: // &
        buffer.write('&amp;');
      case 0x3C: // <
        buffer.write('&lt;');
      case 0x3E: // >
        buffer.write('&gt;');
      case 0x22: // "
        buffer.write('&quot;');
      case 0x27: // '
        buffer.write('&apos;');
      default:
        buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

/// 转义 XML 属性值（与文本转义相同，额外保证引号安全）。
String escapeXmlAttribute(String value) => escapeXml(value);

/// 格式化 UPnP 时长：`H:MM:SS`，带毫秒时追加 `.fff`。
String formatUpnpDuration(Duration duration) {
  final negative = duration.isNegative;
  final d = negative ? -duration : duration;
  final hours = d.inHours;
  final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  final millis = d.inMilliseconds.remainder(1000);
  final base = '$hours:$minutes:$seconds';
  final text = millis == 0
      ? base
      : '$base.${millis.toString().padLeft(3, '0')}';
  return negative ? '-$text' : text;
}

/// 解析 UPnP 时间字符串（`H:MM:SS` / `HH:MM:SS.fff` / `MM:SS`）。
///
/// 空串、`NOT_IMPLEMENTED` 或非法格式返回 null。
Duration? parseUpnpDuration(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final negative = trimmed.startsWith('-');
  final body = negative ? trimmed.substring(1) : trimmed;
  final parts = body.split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  double seconds = 0;
  if (parts.length == 3) {
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    final s = double.tryParse(parts[2]);
    if (h == null || m == null || s == null) return null;
    seconds = h * 3600 + m * 60 + s;
  } else {
    final m = int.tryParse(parts[0]);
    final s = double.tryParse(parts[1]);
    if (m == null || s == null) return null;
    seconds = m * 60 + s;
  }
  final ms = (seconds * 1000).round();
  final result = Duration(milliseconds: ms);
  return negative ? -result : result;
}

/// 生成 DIDL-Lite XML 字符串。
String buildDidlLite(DidlMetadata metadata) {
  final protocolInfo =
      metadata.protocolInfo ??
      'http-get:*:${metadata.mimeType}:DLNA.ORG_OP=01;DLNA.ORG_CI=0';
  final buffer = StringBuffer()
    ..write('<?xml version="1.0" encoding="utf-8"?>')
    ..write(
      '<DIDL-Lite xmlns="${DidlNamespace.didl}" '
      'xmlns:dc="${DidlNamespace.dc}" '
      'xmlns:upnp="${DidlNamespace.upnp}" '
      'xmlns:dlna="${DidlNamespace.dlna}">',
    )
    ..write(
      '<item id="${escapeXmlAttribute(metadata.id)}" '
      'parentID="${escapeXmlAttribute(metadata.parentId)}" '
      'restricted="1">',
    )
    ..write('<dc:title>${escapeXml(metadata.title)}</dc:title>');
  final artist = metadata.artist;
  if (artist != null && artist.trim().isNotEmpty) {
    buffer.write('<upnp:artist>${escapeXml(artist)}</upnp:artist>');
  }
  final album = metadata.album;
  if (album != null && album.trim().isNotEmpty) {
    buffer.write('<upnp:album>${escapeXml(album)}</upnp:album>');
  }
  final art = metadata.albumArtUri;
  if (art != null && art.trim().isNotEmpty) {
    buffer.write('<upnp:albumArtURI>${escapeXml(art)}</upnp:albumArtURI>');
  }
  buffer.write('<upnp:class>${escapeXml(metadata.upnpClass)}</upnp:class>');
  buffer.write('<res protocolInfo="${escapeXmlAttribute(protocolInfo)}"');
  if (metadata.sizeBytes != null) {
    buffer.write(' size="${metadata.sizeBytes}"');
  }
  final duration = metadata.duration;
  if (duration != null) {
    buffer.write(' duration="${formatUpnpDuration(duration)}"');
  }
  buffer
    ..write('>')
    ..write(escapeXml(metadata.resourceUrl))
    ..write('</res>')
    ..write('</item>')
    ..write('</DIDL-Lite>');
  return buffer.toString();
}

/// 解析 DIDL-Lite XML，返回其中的 `item` / `container` 条目。
///
/// XML 畸形时返回空列表，不向调用方抛异常。
List<DidlItem> parseDidlLite(String? xmlText) {
  if (xmlText == null || xmlText.trim().isEmpty) return const [];
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xmlText);
  } catch (_) {
    return const [];
  }
  final items = <DidlItem>[];
  for (final element in document.descendants.whereType<XmlElement>()) {
    final local = element.name.local;
    if (local != 'item' && local != 'container') continue;
    String? title;
    String? artist;
    String? album;
    String? albumArt;
    String? upnpClass;
    String? resourceUrl;
    String? mimeType;
    String? protocolInfo;
    int? sizeBytes;
    Duration? duration;
    for (final child in element.children.whereType<XmlElement>()) {
      switch (child.name.local) {
        case 'title':
          title ??= child.innerText.trim();
        case 'artist':
          artist ??= child.innerText.trim();
        case 'album':
          album ??= child.innerText.trim();
        case 'albumArtURI':
          albumArt ??= child.innerText.trim();
        case 'class':
          upnpClass ??= child.innerText.trim();
        case 'res':
          if (resourceUrl == null) {
            resourceUrl = child.innerText.trim();
            protocolInfo = child.getAttribute('protocolInfo');
            mimeType = _mimeFromProtocolInfo(protocolInfo);
            sizeBytes = int.tryParse(child.getAttribute('size') ?? '');
            duration = parseUpnpDuration(child.getAttribute('duration'));
          }
      }
    }
    items.add(
      DidlItem(
        id: element.getAttribute('id') ?? '',
        parentId: element.getAttribute('parentID'),
        title: title ?? '',
        artist: artist == null || artist.isEmpty ? null : artist,
        album: album == null || album.isEmpty ? null : album,
        albumArtUri: albumArt == null || albumArt.isEmpty ? null : albumArt,
        upnpClass: upnpClass,
        resourceUrl: resourceUrl == null || resourceUrl.isEmpty
            ? null
            : resourceUrl,
        mimeType: mimeType,
        protocolInfo: protocolInfo,
        sizeBytes: sizeBytes,
        duration: duration,
      ),
    );
  }
  return items;
}

String? _mimeFromProtocolInfo(String? protocolInfo) {
  if (protocolInfo == null) return null;
  final parts = protocolInfo.split(':');
  if (parts.length < 3) return null;
  final mime = parts[2].trim();
  if (mime.isEmpty || mime == '*') return null;
  return mime;
}
