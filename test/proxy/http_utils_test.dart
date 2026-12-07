import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/media_proxy_http_utils.dart';

/// 本地代理的 HTTP 工具函数。
///
/// Range 解析是 416 / 断点续传行为的地基：解析错了会回错状态码或
/// 把区间数据写进缓存。这里把边界情况逐条钉住。
void main() {
  group('parseRange', () {
    test('普通区间', () {
      expect(parseRange('bytes=0-99', 1000), (0, 99));
      expect(parseRange('bytes=500-999', 1000), (500, 999));
    });

    test('只给起点时取到末尾', () {
      expect(parseRange('bytes=900-', 1000), (900, 999));
    });

    test('后缀区间表示最后 N 个字节', () {
      expect(parseRange('bytes=-100', 1000), (900, 999));
    });

    test('终点超出总长时夹到末尾', () {
      expect(parseRange('bytes=900-5000', 1000), (900, 999));
    });

    test('起点越界返回 null（调用方据此回 416）', () {
      expect(parseRange('bytes=1000-', 1000), isNull);
      expect(parseRange('bytes=2000-3000', 1000), isNull);
    });

    test('终点小于起点返回 null', () {
      expect(parseRange('bytes=500-100', 1000), isNull);
    });

    test('非 bytes 单位或多段只取第一段', () {
      expect(parseRange('items=0-10', 1000), isNull);
      expect(parseRange('bytes=0-10,20-30', 1000), (0, 10));
    });

    test('空值与畸形值不抛异常', () {
      expect(parseRange(null, 1000), isNull);
      expect(parseRange('', 1000), isNull);
      expect(parseRange('bytes=abc', 1000), isNull);
    });
  });

  group('looksLikeAudio', () {
    test('音频与通用二进制放行', () {
      expect(looksLikeAudio('audio/mpeg'), isTrue);
      expect(looksLikeAudio('audio/flac'), isTrue);
      expect(looksLikeAudio('video/mp4'), isTrue);
      expect(looksLikeAudio('application/octet-stream'), isTrue);
    });

    test('空 MIME 放行（部分 CDN 不返回类型）', () {
      expect(looksLikeAudio(''), isTrue);
    });

    test('错误页明确排除', () {
      expect(looksLikeAudio('text/html'), isFalse);
      expect(looksLikeAudio('application/json'), isFalse);
    });
  });

  group('guessAudioType', () {
    test('按扩展名推断', () {
      expect(guessAudioType('https://a.test/x.flac'), 'audio/flac');
      expect(guessAudioType('https://a.test/x.m4a'), 'audio/mp4');
      expect(guessAudioType('https://a.test/x.ogg'), 'audio/ogg');
      expect(guessAudioType('https://a.test/x.wav'), 'audio/wav');
    });

    test('未知扩展名兜底 mp3', () {
      expect(guessAudioType('https://a.test/x'), 'audio/mpeg');
      expect(guessAudioType('not a url'), 'audio/mpeg');
    });
  });

  group('guessImageType', () {
    test('按扩展名推断', () {
      expect(guessImageType('https://a.test/x.png'), 'image/png');
      expect(guessImageType('https://a.test/x.webp'), 'image/webp');
      expect(guessImageType('https://a.test/x.gif'), 'image/gif');
    });

    test('未知扩展名兜底 jpeg', () {
      expect(guessImageType('https://a.test/cover'), 'image/jpeg');
    });
  });
}
