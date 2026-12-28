import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/filesource/data/local_file_source.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 文件源走本地代理 `/filesrc` 的转发：整文件 200、Range 206、缺失 404。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late Directory media;
  late MediaProxyServer proxy;
  late LocalFileSource source;

  final bytes = List<int>.generate(4096, (i) => i % 251);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_filesrc');
    media = await Directory.systemTemp.createTemp('pomelo_media_filesrc');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    await File('${media.path}/song.flac').writeAsBytes(bytes);
    source = LocalFileSource(id: 7, rootPath: media.path);
    proxy = (await MediaProxyServer.start())!;
    proxy.fileSourceReader = (fileSourceId, path, {range}) async {
      if (fileSourceId != 7) return null;
      try {
        return await source.openRead(path, range: range);
      } on FileSystemException {
        return null;
      }
    };
  });

  tearDown(() async {
    MediaLinkCache.instance = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
    if (await media.exists()) await media.delete(recursive: true);
  });

  test('整文件请求返回 200 与完整字节', () async {
    final url = proxy.fileSourceUrl(
      'track-1',
      fileSourceId: 7,
      path: 'song.flac',
    )!;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      final body = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      expect(res.statusCode, HttpStatus.ok);
      expect(res.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(res.headers.contentType?.mimeType, 'audio/flac');
      expect(res.headers.contentLength, bytes.length);
      expect(body, bytes);
    } finally {
      client.close(force: true);
    }
  });

  test('Range 请求返回 206 与对应区间', () async {
    final url = proxy.fileSourceUrl(
      'track-2',
      fileSourceId: 7,
      path: 'song.flac',
    )!;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
      final res = await req.close();
      final body = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      expect(res.statusCode, HttpStatus.partialContent);
      expect(
        res.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 100-199/${bytes.length}',
      );
      expect(res.headers.contentLength, 100);
      expect(body, bytes.sublist(100, 200));
    } finally {
      client.close(force: true);
    }
  });

  test('文件不存在或读取器未注入时返回 404', () async {
    final missing = proxy.fileSourceUrl(
      'track-3',
      fileSourceId: 7,
      path: 'missing.flac',
    )!;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(missing));
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.notFound);
    } finally {
      client.close(force: true);
    }

    proxy.fileSourceReader = null;
    final url = proxy.fileSourceUrl(
      'track-4',
      fileSourceId: 7,
      path: 'song.flac',
    )!;
    final client2 = HttpClient();
    try {
      final req = await client2.getUrl(Uri.parse(url));
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.notFound);
    } finally {
      client2.close(force: true);
    }
  });

  test('注入 fileSourceStat 后：Range 请求只调用一次 openRead（不再整文件探测）', () async {
    var openCalls = 0;
    var statCalls = 0;
    final requestedRanges = <ByteRange?>[];
    proxy.fileSourceStat = (fileSourceId, path) async {
      if (fileSourceId != 7) return null;
      statCalls++;
      return source.stat(path);
    };
    proxy.fileSourceReader = (fileSourceId, path, {range}) async {
      if (fileSourceId != 7) return null;
      openCalls++;
      requestedRanges.add(range);
      try {
        return await source.openRead(path, range: range);
      } on FileSystemException {
        return null;
      }
    };
    final url = proxy.fileSourceUrl(
      'track-stat-1',
      fileSourceId: 7,
      path: 'song.flac',
    )!;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
      final res = await req.close();
      final body = await res.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      expect(res.statusCode, HttpStatus.partialContent);
      expect(body, bytes.sublist(100, 200));
      expect(statCalls, 1);
      expect(openCalls, 1, reason: '只发一次带 Range 的读取，不能先整文件探测');
      expect(requestedRanges, [const ByteRange(100, 199)]);
    } finally {
      client.close(force: true);
    }
  });

  test('注入 fileSourceStat 后：文件不存在在写响应头前返回 404', () async {
    proxy.fileSourceStat = (fileSourceId, path) async {
      if (fileSourceId != 7) return null;
      return source.stat(path);
    };
    final missing = proxy.fileSourceUrl(
      'track-stat-2',
      fileSourceId: 7,
      path: 'missing.flac',
    )!;
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(missing));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-99');
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.notFound);
      expect(res.headers.value(HttpHeaders.contentRangeHeader), isNull);
    } finally {
      client.close(force: true);
    }
  });
}
