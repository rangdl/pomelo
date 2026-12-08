import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as libmpv;

/// 清理 media_kit 遗留在本进程里的 mpv 句柄，避免热重启时整个进程崩溃。
///
/// media_kit 在 debug 下会把每个 mpv 句柄写进
/// `%TEMP%/com.alexmercerind.media_kit.NativeReferenceHolder.<pid>`，
/// 热重启后由 `MediaKit.ensureInitialized()` 统一给它们发 `quit`。
/// 但句柄上的唤醒回调是 `NativeCallable.listener`：旧 Isolate 被热重启杀掉后，
/// 回调占用的内存已经回收，libmpv 一旦回调就会跳到已释放的地址
/// （Windows 上表现为 0xC0000005 执行访问冲突，进程直接退出，没有任何 Dart 异常）。
///
/// 因此这里抢在 `MediaKit.ensureInitialized()` 之前把唤醒回调清掉，
/// 再交给 media_kit 正常 `quit`——这与它自己 `dispose()` 里的顺序一致。
void clearStaleMediaKitHandles() {
  // 句柄缓冲只在 debug 下存在；其它平台走 Isolate 轮询，没有这个回调。
  if (!kDebugMode || !Platform.isWindows) return;

  final file = File(
    '${Directory.systemTemp.path}'
    '${Platform.pathSeparator}'
    'com.alexmercerind.media_kit.NativeReferenceHolder.$pid',
  );
  if (!file.existsSync()) return;

  int? bufferAddress;
  try {
    bufferAddress = int.tryParse(file.readAsStringSync().trim());
  } on FileSystemException catch (e) {
    debugPrint('[media_kit-guard] 读取残留句柄失败：$e');
    return;
  }
  if (bufferAddress == null) return;

  final buffer = Pointer<IntPtr>.fromAddress(bufferAddress);
  final handles = <Pointer<Void>>[];
  // 缓冲区大小固定为 NativeReferenceHolder.kReferenceBufferSize。
  for (var i = 0; i < 512; i++) {
    final entry = buffer + i;
    final address = entry.value;
    if (address == 0) continue;
    handles.add(Pointer<Void>.fromAddress(address));
    // 清零，避免 media_kit 再对同一个句柄 quit 一次。
    entry.value = 0;
  }
  if (handles.isEmpty) return;

  final mpv = libmpv.MPV(DynamicLibrary.open('libmpv-2.dll'));
  final quit = 'quit'.toNativeUtf8();
  try {
    for (final handle in handles) {
      final ctx = handle.cast<libmpv.mpv_handle>();
      mpv.mpv_set_wakeup_callback(ctx, nullptr, nullptr);
      mpv.mpv_command_string(ctx, quit.cast<Int8>());
    }
    debugPrint('[media_kit-guard] 已清理 ${handles.length} 个热重启残留的 mpv 句柄');
  } catch (e) {
    // 清理失败不应该拦住启动，最坏情况回到没有守卫时的行为。
    debugPrint('[media_kit-guard] 清理残留句柄失败：$e');
  } finally {
    malloc.free(quit);
  }
}
