import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Android Wi-Fi 组播锁。
///
/// Android 的 Wi-Fi 芯片在息屏/省电时会过滤组播包，SSDP（239.255.255.250）
/// 的 NOTIFY 与部分设备的 M-SEARCH 响应收不到。Manifest 里声明了
/// `CHANGE_WIFI_MULTICAST_STATE`，但必须在运行期通过 `WifiManager.MulticastLock`
/// 真正持有锁才生效。
///
/// 这里按引用计数管理：发现页同时做「扫描 + 监听」时会各持有一份，
/// 全部结束后才释放。非 Android 平台与测试环境（无平台通道）直接忽略。
abstract final class MulticastLock {
  static const MethodChannel _channel = MethodChannel('pomelo/network');
  static int _refCount = 0;

  static Future<void> acquire() async {
    if (!Platform.isAndroid) return;
    _refCount++;
    // 每次都幂等调原生（原生侧已持锁就直接返回）：即使 Activity 重建导致
    // 通道重新注册，也不会出现「Dart 计数 > 0 但原生锁已丢」的死锁。
    try {
      await _channel.invokeMethod<void>('acquireMulticast');
    } catch (_) {
      // 平台侧不可用（测试/旧版本）时忽略，不影响普通单播响应。
    }
  }

  static Future<void> release() async {
    if (!Platform.isAndroid) return;
    if (_refCount == 0) return;
    _refCount--;
    if (_refCount > 0) return;
    try {
      await _channel.invokeMethod<void>('releaseMulticast');
    } catch (_) {
      // 同上：忽略平台通道异常。
    }
  }
}
