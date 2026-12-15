import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 同一请求内的弱网断流续传：
/// 上游第一次连接只发前段就断开，代理必须带 `Range: bytes=<已收>-`
/// 重连并继续写同一个临时文件，收满后才归档。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late ServerSocket upstream;
  late int upstreamPort;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(200 * 1024, (i) => i % 256);
  final upstreamRanges = <String?>[];
  var failFirstConnection = true;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_resume');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    upstreamRanges.clear();
    failFirstConnection = true;

    // 用原始 ServerSocket 手写 HTTP/1.1 响应：HttpServer 无法在发送部分
    // 响应体后主动断开连接，而这里要模拟的正是上游中途断流。
    upstream = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    upstreamPort = upstream.port;
    upstream.listen((socket) async {
      final buffer = <int>[];
      late StreamSubscription<List<int>> sub;
      sub = socket.listen(
        (chunk) {
          buffer.addAll(chunk);
          final text = String.fromCharCodes(buffer);
          if (!text.contains('\r\n\r\n')) return;
          sub.cancel();
          final lines = text.split('\r\n');
          String? range;
          for (final line in lines) {
            final lower = line.toLowerCase();
            if (lower.startsWith('range:')) {
              range = line.substring(line.indexOf(':') + 1).trim();
            }
          }
          upstreamRanges.add(range);
          var start = 0;
          if (range != null) {
            final m = RegExp(r'bytes=(\d+)-').firstMatch(range);
            if (m != null) start = int.parse(m.group(1)!);
          }
          final slice = audioBytes.sublist(start);
          final header = StringBuffer()
            ..write('HTTP/1.1 ')
            ..write(range == null ? '200 OK' : '206 Partial Content')
            ..write('\r\nContent-Type: audio/mpeg\r\n')
            ..write('Accept-Ranges: bytes\r\n')
            ..write('Content-Length: ${slice.length}\r\n')
            ..write('Connection: close\r\n');
          if (range != null) {
            header.write(
              'Content-Range: bytes $start-${audioBytes.length - 1}/'
              '${audioBytes.length}\r\n',
            );
          }
          header.write('\r\n');
          if (failFirstConnection && range == null) {
            failFirstConnection = false;
            // 只发前 64KB 就销毁连接，模拟弱网断流。
            socket.add([
              ...header.toString().codeUnits,
              ...slice.sublist(0, 64 * 1024),
            ]);
            socket.destroy();
            return;
          }
          socket.add([...header.toString().codeUnits, ...slice]);
          socket.close();
        },
        onError: (_) {
          socket.destroy();
        },
      );
    });

    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:$upstreamPort/track.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    await upstream.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  const item = Track(
    id: 'song-resume',
    title: 'song-resume',
    trackSources: [
      TrackSource(id: 'song-resume', raw: {'_pluginId': 'p1'}),
    ],
  );

  test('断流后自动 Range 续传，客户端拿到完整内容且缓存归档', () async {
    final url = proxy.registerTrack('kresume', item: item, quality: '320k');
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close();
      final body = <int>[];
      await for (final chunk in res) {
        body.addAll(chunk);
      }

      expect(body.length, audioBytes.length, reason: '续传后应收到完整长度');
      expect(body, audioBytes, reason: '续传内容必须与上游逐字节一致');

      final resumeRequests = upstreamRanges.where(
        (r) => r != null && r != 'bytes=0-',
      );
      expect(
        resumeRequests,
        isNotEmpty,
        reason: '断流后应发起非零 Range 续传请求，实际：$upstreamRanges',
      );
      expect(resumeRequests.first, startsWith('bytes='));
    } finally {
      client.close(force: true);
    }

    // 等归档落定，再请求一次应命中本地缓存（不再打上游）。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final before = upstreamRanges.length;
    final client2 = HttpClient();
    try {
      final req = await client2.getUrl(Uri.parse(url));
      final res = await req.close();
      final n = await res.fold<int>(0, (a, c) => a + c.length);
      expect(n, audioBytes.length);
    } finally {
      client2.close(force: true);
    }
    expect(upstreamRanges.length, before, reason: '归档后应直接读本地缓存');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('续传响应 Content-Range 起点不对时放弃续传，不拼错文件', () {
    expect(
      MediaProxyServer.isAcceptableResumeResponse(
        statusCode: HttpStatus.partialContent,
        contentRange: 'bytes 1000-1999/2000',
        expectedStart: 1000,
      ),
      isTrue,
    );
    expect(
      MediaProxyServer.isAcceptableResumeResponse(
        statusCode: HttpStatus.partialContent,
        contentRange: 'bytes 0-1999/2000',
        expectedStart: 1000,
      ),
      isFalse,
    );
    expect(
      MediaProxyServer.isAcceptableResumeResponse(
        statusCode: HttpStatus.ok,
        contentRange: null,
        expectedStart: 1000,
      ),
      isFalse,
    );
  });

  test('试听片段判定：时长 ≥2 分钟但体积不足 520KB', () {
    expect(
      MediaProxyServer.looksLikeShortTrial(
        received: 300 * 1024,
        duration: const Duration(minutes: 4),
        expectedLength: 300 * 1024,
      ),
      isTrue,
    );
    expect(
      MediaProxyServer.looksLikeShortTrial(
        received: 2 * 1024 * 1024,
        duration: const Duration(minutes: 4),
        expectedLength: 2 * 1024 * 1024,
      ),
      isFalse,
    );
    expect(
      MediaProxyServer.looksLikeShortTrial(
        received: 100 * 1024,
        duration: null,
        expectedLength: 100 * 1024,
      ),
      isFalse,
    );
    expect(
      MediaProxyServer.looksLikeShortTrial(
        received: 100 * 1024,
        duration: const Duration(seconds: 30),
        expectedLength: 100 * 1024,
      ),
      isFalse,
    );
  });
}
