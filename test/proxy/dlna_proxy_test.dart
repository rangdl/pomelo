import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';
import 'package:pomelo/shared/models/track.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 代理的 DLNA 能力：LAN 监听、lanStreamUrl、响应头、HEAD 探测。
///
/// 测试环境可能没有局域网 IPv4（容器只有回环），因此：
/// - 有 LAN 地址时验证 enableLan 后通过 lanStreamUrl 能拉到完整音频；
/// - 无论如何都验证响应头与 HEAD 行为（本地 loopback 路径同样生效）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory tmp;
  late HttpServer upstream;
  late MediaProxyServer proxy;

  final audioBytes = List<int>.generate(64 * 1024, (i) => i % 256);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_proxy_dlna');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'mpeg');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.contentLength = audioBytes.length;
      if (req.method != 'HEAD') res.add(audioBytes);
      await res.close();
    });
    proxy = (await MediaProxyServer.start())!;
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${upstream.port}/t.mp3',
        null,
        true,
      );
    };
  });

  tearDown(() async {
    await proxy.disableLan();
    await upstream.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Track track() => const Track(
    title: '测试',
    artists: ['歌手'],
    album: '专辑',
    duration: Duration(seconds: 200),
  );

  /// 构造合法的最小 WAV：byteRate=16000、data=64000 字节 → 时长 4 秒。
  List<int> wavBytes() {
    const byteRate = 16000;
    const dataSize = 64000;
    final b = List<int>.filled(44 + dataSize, 0);
    void putAscii(int offset, String s) {
      for (var i = 0; i < s.length; i++) {
        b[offset + i] = s.codeUnitAt(i);
      }
    }

    void putU32LE(int offset, int v) {
      b[offset] = v & 0xFF;
      b[offset + 1] = (v >> 8) & 0xFF;
      b[offset + 2] = (v >> 16) & 0xFF;
      b[offset + 3] = (v >> 24) & 0xFF;
    }

    putAscii(0, 'RIFF');
    putU32LE(4, b.length - 8);
    putAscii(8, 'WAVE');
    putAscii(12, 'fmt ');
    putU32LE(16, 16);
    b[20] = 1; // PCM
    b[22] = 1; // 单声道
    putU32LE(24, 8000); // sampleRate
    putU32LE(28, byteRate);
    b[32] = 1;
    b[34] = 16;
    putAscii(36, 'data');
    putU32LE(40, dataSize);
    return b;
  }

  test('合法 WAV 归档后响应带时长头，cachedDuration 返回容器时长', () async {
    final wav = wavBytes();
    final wavUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => wavUpstream.close(force: true));
    wavUpstream.listen((req) async {
      final res = req.response;
      res.headers.contentType = ContentType('audio', 'wav');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.contentLength = wav.length;
      if (req.method != 'HEAD') res.add(wav);
      await res.close();
    });
    proxy.trackResolver = (item, quality, {required onProgress}) async {
      return ProxiedSource(
        'http://127.0.0.1:${wavUpstream.port}/t.wav',
        null,
        true,
      );
    };

    // 曲目声明时长为 10 秒（故意与真实 4 秒不同），确认优先返回容器解析值。
    const declaredTrack = Track(
      title: '测试',
      artists: ['歌手'],
      album: '专辑',
      duration: Duration(seconds: 10),
    );
    final url = proxy.registerTrack(
      'key-duration',
      item: declaredTrack,
      quality: 'standard',
    );
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      await res.drain<void>();

      // 等后台任务归档并写入时长索引（失败时不是仅靠声明时长兜底）。
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      Duration? cached;
      while (DateTime.now().isBefore(deadline)) {
        cached = proxy.cachedDuration('key-duration');
        if (cached == const Duration(seconds: 4)) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        proxy.cachedDuration('key-duration'),
        const Duration(seconds: 4),
        reason: '归档时解析出的容器时长应写入缓存索引并优先于声明时长',
      );

      // 第二次请求命中完整缓存，响应头带统一时长。
      final req2 = await client.getUrl(Uri.parse(url));
      final res2 = await req2.close();
      expect(res2.statusCode, HttpStatus.ok);
      expect(res2.headers.value('Content-Duration'), '4');
      expect(res2.headers.value('X-Content-Duration'), '4');
      await res2.drain<void>();
    } finally {
      client.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('本地响应带 DLNA 传输头，且支持 HEAD 探测', () async {
    final url = proxy.registerTrack(
      'key-dlna',
      item: track(),
      quality: 'standard',
    );
    final client = HttpClient();
    try {
      final head = await client.headUrl(Uri.parse(url));
      final headRes = await head.close();
      expect(headRes.statusCode, HttpStatus.ok);
      expect(headRes.headers.value('transferMode.dlna.org'), 'Streaming');
      expect(
        headRes.headers.value('contentFeatures.dlna.org'),
        contains('DLNA.ORG_OP=01'),
      );
      expect(headRes.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      await headRes.drain<void>();

      final get = await client.getUrl(Uri.parse(url));
      final getRes = await get.close();
      expect(getRes.statusCode, HttpStatus.ok);
      expect(getRes.headers.value('transferMode.dlna.org'), 'Streaming');
      final bytes = await getRes.fold<List<int>>(
        <int>[],
        (a, b) => a..addAll(b),
      );
      expect(bytes.length, audioBytes.length);
    } finally {
      client.close(force: true);
    }
  });

  test('enableLan 后可通过 lanStreamUrl 拉流；未开启时返回 null', () async {
    expect(proxy.lanStreamUrl('key-lan'), isNull);
    expect(proxy.lanBaseUrl, isNull);

    final base = await proxy.enableLan();
    final ip = await MediaProxyServer.pickLanIpv4();
    if (base == null) {
      // 无局域网网卡的环境（如仅回环的容器）：跳过网络拉流断言。
      expect(ip, isNull);
      return;
    }
    expect(proxy.lanListening, isTrue);
    // 地址由曲目信息直接生成；登记运行期上下文供代理取链。
    proxy.registerTrack('key-lan', item: track(), quality: 'standard');
    final lanUrl = proxy.lanStreamUrl('key-lan', item: track());
    expect(lanUrl, isNotNull);
    expect(lanUrl!, startsWith(base));

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(lanUrl));
      final res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      expect(bytes.length, audioBytes.length);
    } finally {
      client.close(force: true);
      await proxy.disableLan();
    }
    expect(proxy.lanListening, isFalse);
    expect(proxy.lanStreamUrl('key-lan'), isNull);
  });
}
