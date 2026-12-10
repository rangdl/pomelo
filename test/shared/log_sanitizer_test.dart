import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/logging/log_sanitizer.dart';

/// 日志脱敏的回归。
///
/// 这些日志会被「导出」分享出去，播放地址里带着 CDN 签名与时效参数，
/// 泄露等于把用户可用的链接送人。
void main() {
  group('URL 脱敏', () {
    test('保留 scheme + host + path，抹掉 query', () {
      final out = sanitizeLogText(
        '取链成功 url=https://cdn.example.com/a/b.mp3?sign=abc&t=123',
      );
      expect(out, contains('https://cdn.example.com/a/b.mp3'));
      expect(out, contains(redactedUrlMark));
      expect(out, isNot(contains('sign=abc')));
      expect(out, isNot(contains('t=123')));
    });

    test('无 query 的 URL 原样保留', () {
      const url = 'https://cdn.example.com/a/b.mp3';
      expect(sanitizeLogText('url=$url'), contains(url));
    });

    test('fragment 也抹掉', () {
      final out = sanitizeLogText('see https://h.com/x#access_token=leak');
      expect(out, isNot(contains('access_token')));
      expect(out, contains('https://h.com/x'));
    });

    test('协议相对地址（//host/path?sign=）也处理', () {
      final out = sanitizeLogText('src=//cdn.example.com/a.mp3?sign=zzz');
      expect(out, isNot(contains('zzz')));
      expect(out, contains('//cdn.example.com/a.mp3'));
    });

    test('带端口与 userinfo 的地址保留 authority', () {
      final out = sanitizeLogText('https://u:p@h.example.com:8443/x?sig=1');
      expect(out, isNot(contains('sig=1')));
      expect(out, contains('h.example.com:8443/x'));
    });

    test('一行里多个 URL 都脱敏', () {
      final out = sanitizeLogText(
        'a=https://a.com/1?s=1 b=https://b.com/2?s=2',
      );
      expect(out, isNot(contains('s=1')));
      expect(out, isNot(contains('s=2')));
      expect(out, contains('https://a.com/1'));
      expect(out, contains('https://b.com/2'));
    });
  });

  group('键值对脱敏', () {
    test('token= 形式', () {
      final out = sanitizeLogText('login token=abc123 done');
      expect(out, isNot(contains('abc123')));
      expect(out, contains('token=$redactedMark'));
    });

    test('带引号的 JSON 形态', () {
      final out = sanitizeLogText('{"access_token":"secret-value"}');
      expect(out, isNot(contains('secret-value')));
      expect(out, contains('"$redactedMark"'));
    });

    test('键名包含匹配（refreshToken / x-auth-token）', () {
      expect(sanitizeLogText('refreshToken=zzz'), isNot(contains('zzz')));
      expect(sanitizeLogText('x-auth-token: qqq'), isNot(contains('qqq')));
    });

    test('cookie / password / uid 都抹', () {
      for (final line in [
        'cookie=SID=deadbeef',
        'password=hunter2',
        'uid=1234567',
        'credential=abc',
      ]) {
        final out = sanitizeLogText(line);
        expect(out, isNot(contains('deadbeef')), reason: '未脱敏: $line');
        expect(out, isNot(contains('hunter2')));
        expect(out, isNot(contains('1234567')));
      }
    });

    test('普通字段不受影响', () {
      final out = sanitizeLogText(
        'host=cdn.example.com quality=320k codec=aac',
      );
      expect(out, 'host=cdn.example.com quality=320k codec=aac');
    });

    test('message 里的普通文本不被误伤', () {
      const line = '播放提前结束，按流中断处理 ratio=0.42 plugin=kg';
      expect(sanitizeLogText(line), line);
    });
  });

  group('边界', () {
    test('空串原样返回', () {
      expect(sanitizeLogText(''), '');
    });

    test('没有敏感内容时逐字不变', () {
      const line = '2026-12-10 12:00:00.000 [I] playback 开始播放 track=晴天';
      expect(sanitizeLogText(line), line);
    });

    test('幂等：脱敏两次结果相同', () {
      const raw = 'url=https://cdn.com/a.mp3?sign=x&token=y token=abc';
      final once = sanitizeLogText(raw);
      expect(sanitizeLogText(once), once);
    });

    test('URL 内的敏感键先被 URL 规则吃掉，不留半截', () {
      final out = sanitizeLogText('https://h.com/x?token=abc');
      expect(out, contains('https://h.com/x'));
      expect(out, isNot(contains('abc')));
      // 不能出现 `https://h.com/x?token=[REDACTED]` 这种半截形态。
      expect(out, isNot(contains('?token=')));
    });
  });
}
