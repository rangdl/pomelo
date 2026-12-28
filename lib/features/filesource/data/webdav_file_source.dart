import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import '../domain/file_source.dart';
import 'file_source_config.dart';
import 'local_file_source.dart';

/// WebDAV 文件源：HTTP `PROPFIND` 列目录 / `GET` + `Range` 读取。
///
/// 直接使用 `dart:io` 的 [HttpClient]，不依赖第三方 WebDAV 包：
/// 备份模块的 [WebDavClient] 带坚果云限流与 MKCOL 逻辑，面向备份上传，
/// 这里只需要只读浏览与 Range 读取。
class WebDavFileSource implements FileSource {
  WebDavFileSource({
    required this.id,
    required this.rootPath,
    required this.config,
    HttpClient? client,
  }) : _client = client ?? _newClient(config);

  @override
  final int id;

  @override
  final String rootPath;

  final FileSourceConfig config;
  final HttpClient _client;

  @override
  FileSourceKind get kind => FileSourceKind.webdav;

  static HttpClient _newClient(FileSourceConfig config) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    if (config.allowInvalidCertificate) {
      client.badCertificateCallback = (cert, host, port) => true;
    }
    return client;
  }

  String get _baseUrl {
    final host = config.host;
    if (host.isEmpty) throw StateError('WebDAV 缺少主机地址');
    final scheme = config.secure || config.port == 443 ? 'https' : 'http';
    final port = config.port;
    final defaultPort = scheme == 'https' ? 443 : 80;
    final authority = (port != null && port != defaultPort)
        ? '$host:$port'
        : host;
    final root = FileSourceConfig.normalizeRelative(config.path);
    return root.isEmpty ? '$scheme://$authority' : '$scheme://$authority/$root';
  }

  Uri _uriFor(String relative) {
    final rel = FileSourceConfig.normalizeRelative(relative);
    final base = _baseUrl;
    if (rel.isEmpty) return Uri.parse('$base/');
    final encoded = rel
        .split('/')
        .where((s) => s.isNotEmpty)
        .map(Uri.encodeComponent)
        .join('/');
    return Uri.parse('$base/$encoded');
  }

  String? get _authHeader {
    if (config.username.isEmpty && config.password.isEmpty) return null;
    final raw = '${config.username}:${config.password}';
    return 'Basic ${base64Encode(utf8.encode(raw))}';
  }

  Future<HttpClientRequest> _open(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    final request = await _client.openUrl(method, uri);
    final auth = _authHeader;
    if (auth != null) {
      request.headers.set(HttpHeaders.authorizationHeader, auth);
    }
    headers.forEach(request.headers.set);
    return request;
  }

  /// 从 WebDAV 多状态响应里解析条目。
  List<FileEntry> _parsePropfind(String xmlText, String requestPath) {
    final document = XmlDocument.parse(xmlText);
    final out = <FileEntry>[];
    final reqNorm = FileSourceConfig.normalizeRelative(requestPath);
    for (final response in document.findAllElements(
      'response',
      namespaceUri: '*',
    )) {
      String? href;
      bool isDir = false;
      var size = 0;
      var mtimeMs = 0;
      for (final child in response.descendants.whereType<XmlElement>()) {
        final local = child.name.local;
        if (local == 'href' && href == null) {
          href = child.innerText.trim();
        } else if (local == 'collection') {
          isDir = true;
        } else if (local == 'getcontentlength') {
          size = int.tryParse(child.innerText.trim()) ?? 0;
        } else if (local == 'getlastmodified') {
          try {
            mtimeMs = HttpDate.parse(child.innerText.trim())
                .millisecondsSinceEpoch;
          } catch (_) {
            // 时间格式不合规时保持 0。
          }
        }
      }
      if (href == null || href.isEmpty) continue;
      final decoded = Uri.decodeFull(Uri.parse(href).path);
      // 只取相对根目录的路径：服务端可能返回带 base path 的完整 href。
      final rootSeg = FileSourceConfig.normalizeRelative(config.path);
      var rel = FileSourceConfig.normalizeRelative(decoded);
      // 只在路径段边界处剥离根前缀：root='music' 时不能误剥 'music2/x.mp3'。
      if (rootSeg.isNotEmpty &&
          (rel == rootSeg || rel.startsWith('$rootSeg/'))) {
        rel = rel.substring(rootSeg.length);
      }
      rel = FileSourceConfig.normalizeRelative(rel);
      if (rel.isEmpty) continue;
      if (rel == reqNorm) continue;
      out.add(
        FileEntry(
          path: rel,
          size: isDir ? 0 : size,
          mtimeMs: mtimeMs,
          isDirectory: isDir,
        ),
      );
    }
    return out;
  }

  Future<List<FileEntry>> _listOne(
    String relative, {
    required int depth,
  }) async {
    final uri = _uriFor(relative);
    final request = await _open(
      'PROPFIND',
      uri,
      headers: {
        'Depth': depth == 1 ? '1' : 'infinity',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
    );
    request.write(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>'
      '</d:prop></d:propfind>',
    );
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode == 207 || response.statusCode == 200) {
      return _parsePropfind(body, relative);
    }
    if (response.statusCode == 404) return const <FileEntry>[];
    throw HttpException('WebDAV PROPFIND 失败（${response.statusCode}）', uri: uri);
  }

  @override
  Stream<FileEntry> list({
    required String path,
    bool recursive = false,
  }) async* {
    final queue = <String>[FileSourceConfig.normalizeRelative(path)];
    final seen = <String>{};
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      if (!seen.add(current)) continue;
      final entries = await _listOne(current, depth: 1);
      for (final entry in entries) {
        yield entry;
        if (recursive && entry.isDirectory) {
          queue.add(entry.path);
        }
      }
    }
  }

  @override
  Future<FileEntry?> stat(String path) async {
    final uri = _uriFor(path);
    final request = await _open(
      'PROPFIND',
      uri,
      headers: {
        'Depth': '0',
        HttpHeaders.contentTypeHeader: 'application/xml; charset=utf-8',
      },
    );
    request.write(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>'
      '</d:prop></d:propfind>',
    );
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    if (response.statusCode == 404) return null;
    if (response.statusCode != 207 && response.statusCode != 200) {
      throw HttpException(
        'WebDAV PROPFIND 失败（${response.statusCode}）',
        uri: uri,
      );
    }
    final document = XmlDocument.parse(body);
    final rel = FileSourceConfig.normalizeRelative(path);
    for (final response in document.findAllElements(
      'response',
      namespaceUri: '*',
    )) {
      var isDir = false;
      var size = 0;
      var mtimeMs = 0;
      for (final child in response.descendants.whereType<XmlElement>()) {
        final local = child.name.local;
        if (local == 'collection') {
          isDir = true;
        } else if (local == 'getcontentlength') {
          size = int.tryParse(child.innerText.trim()) ?? 0;
        } else if (local == 'getlastmodified') {
          try {
            mtimeMs = HttpDate.parse(child.innerText.trim())
                .millisecondsSinceEpoch;
          } catch (_) {}
        }
      }
      return FileEntry(
        path: rel,
        size: isDir ? 0 : size,
        mtimeMs: mtimeMs,
        isDirectory: isDir,
      );
    }
    return null;
  }

  @override
  Future<FileRangeStream> openRead(String path, {ByteRange? range}) async {
    final uri = _uriFor(path);
    // 先 HEAD 拿总长度（部分服务端 PROPFIND 的 contentlength 不可靠）。
    final headReq = await _open('HEAD', uri);
    final headRes = await headReq.close();
    await headRes.drain<void>();
    if (headRes.statusCode == 404) {
      throw FileSystemException('文件不存在', uri.toString());
    }
    var total = 0;
    if (headRes.statusCode >= 400) {
      // 部分服务端不支持 HEAD（405/501 等），回退到 PROPFIND 拿长度；
      // 只有确实不存在（404）才视为文件缺失。
      final meta = await stat(path);
      if (meta == null) {
        throw FileSystemException('文件不存在', uri.toString());
      }
      total = meta.size;
    } else {
      total = headRes.contentLength >= 0 ? headRes.contentLength : 0;
    }

    final headers = <String, String>{};
    if (range != null) {
      headers[HttpHeaders.rangeHeader] = 'bytes=${range.start}-${range.end}';
    }
    final req = await _open('GET', uri, headers: headers);
    final res = await req.close();
    if (res.statusCode != 200 && res.statusCode != 206) {
      await res.drain<void>();
      throw HttpException('WebDAV GET 失败（${res.statusCode}）', uri: uri);
    }
    final contentType = res.headers.contentType?.mimeType;
    // 服务端常把音频文件标成 `application/octet-stream` 或默认的
    // `text/plain`；音频扩展名已知时以扩展名为准，避免播放器判错格式。
    final byExt = audioMimeTypeOfExtension(_extensionOf(path));

    // 带 Range 请求但服务端忽略 Range 返回 200 全量：需要自行截取区间，
    // 否则上层按 range 截取/设 Content-Length 会读到错误字节。
    final ignoreRange = range != null && res.statusCode == 200;
    final stream = ignoreRange
        ? _sliceStream(res, range.start, range.length)
        : res;
    final resolvedTotal = total > 0
        ? total
        : (ignoreRange
              ? (res.contentLength >= 0 ? res.contentLength : range.end + 1)
              : (range == null ? res.contentLength : range.end + 1));
    return FileRangeStream(
      stream: stream,
      totalLength: resolvedTotal,
      contentType: byExt ?? contentType,
    );
  }

  /// 从流中截取 `[start, start + length)` 字节；取消时关闭底层响应流。
  Stream<List<int>> _sliceStream(
    Stream<List<int>> source,
    int start,
    int length,
  ) async* {
    final iterator = StreamIterator<List<int>>(source);
    var toSkip = start;
    var remaining = length;
    try {
      while (remaining > 0 && await iterator.moveNext()) {
        var chunk = iterator.current;
        if (toSkip > 0) {
          if (chunk.length <= toSkip) {
            toSkip -= chunk.length;
            continue;
          }
          chunk = chunk.sublist(toSkip);
          toSkip = 0;
        }
        if (chunk.length > remaining) {
          chunk = chunk.sublist(0, remaining);
        }
        remaining -= chunk.length;
        if (chunk.isNotEmpty) yield chunk;
      }
    } finally {
      await iterator.cancel();
    }
  }

  @override
  Future<void> testConnection() async {
    await _listOne('', depth: 1);
  }

  static String _extensionOf(String path) {
    final slash = path.lastIndexOf('/');
    final name = slash >= 0 ? path.substring(slash + 1) : path;
    final dot = name.lastIndexOf('.');
    return dot >= 0 ? name.substring(dot) : '';
  }

  /// 关闭底层 HttpClient；签名与其它网络文件源（SFTP/SMB/NFS）保持一致。
  @override
  Future<void> close() async => _client.close(force: true);
}
