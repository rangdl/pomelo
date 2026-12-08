import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/media_proxy_server.dart';

/// 拉流收全判定：没写完的残片绝不能当完整缓存归档。
///
/// 曾经这里是 `!clientGone && (length < 0 || received >= length || resumable)`，
/// `resumable` 直接把「完成」短路掉，不校验本次到底收到多少字节。上游在响应头
/// 之后提前断开（移动网络很常见）就会把半截文件 rename 成正式缓存，之后每次
/// 播放都读坏文件，播一两秒就报错——这正是「单曲循环播到第二遍立刻停止」的成因。
void main() {
  test('客户端中途断开：不算完成（残片留给下次续传）', () {
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: true,
        length: 1000,
        received: 1000,
        resumable: false,
      ),
      isFalse,
    );
  });

  test('续传时也要收满才归档（曾经因 resumable 被短路成完成）', () {
    // 本次只收到 300，还剩 700 没来：绝不能归档。
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: 1000,
        received: 300,
        resumable: true,
      ),
      isFalse,
    );
    // 收满了才归档。
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: 1000,
        received: 1000,
        resumable: true,
      ),
      isTrue,
    );
  });

  test('非续传：收满才归档，少一个字节都不行', () {
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: 1000,
        received: 999,
        resumable: false,
      ),
      isFalse,
    );
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: 1000,
        received: 1000,
        resumable: false,
      ),
      isTrue,
    );
  });

  test('长度未知（chunked）时，收到过内容即可归档', () {
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: -1,
        received: 1,
        resumable: false,
      ),
      isTrue,
    );
    expect(
      MediaProxyServer.isDownloadComplete(
        clientGone: false,
        length: -1,
        received: 0,
        resumable: false,
      ),
      isFalse,
    );
  });
}
