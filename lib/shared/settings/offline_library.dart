import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'settings_store.dart';

/// 「边听边存」开关的持久化键。
const String kOfflineLibraryEnabledKey = 'offlineLibraryEnabled';

/// 本地音乐库自定义目录的持久化键。
const String kLocalLibraryPathKey = 'localLibraryPath';

/// 「边听边存」开关：打开后，完整缓存归档时写标签并移入本地音乐库。
///
/// 默认关闭：归档会把缓存文件从应用私有目录搬到用户可见目录并入库，
/// 属于用户需要明确选择的行为。
final offlineLibraryEnabledProvider =
    NotifierProvider<OfflineLibraryEnabledNotifier, bool>(
      OfflineLibraryEnabledNotifier.new,
    );

class OfflineLibraryEnabledNotifier extends Notifier<bool> {
  @override
  bool build() =>
      ref.watch(settingsStoreProvider).read<bool>(kOfflineLibraryEnabledKey) ??
      false;

  /// 恢复默认值并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = false;
    await ref.read(settingsStoreProvider).removeKeys([
      kOfflineLibraryEnabledKey,
    ]);
  }

  Future<void> set(bool value) async {
    if (value == state) return;
    state = value;
    await ref.read(settingsStoreProvider).patch({
      kOfflineLibraryEnabledKey: value,
    });
  }
}

/// 本地音乐库目录：默认位置按平台选用户可访问的目录，也支持自定义。
///
/// - iOS：`Documents` 目录（配合 Info.plist 的 `UIFileSharingEnabled` /
///   `LSSupportsOpeningDocumentsInPlace`，在「文件」App 中可见）；
/// - Android：应用专属外部目录（`getExternalStorageDirectory()`），
///   无需存储权限；
/// - Windows / macOS / Linux：用户下载目录（不可用时退回 Documents）。
///
/// 目录下统一再建一层 `PomeloMusic`，避免把用户目录根直接当作归档目录。
const String kLocalLibraryFolderName = 'PomeloMusic';

/// 解析默认的本地音乐库根目录（不包含 `PomeloMusic` 子目录）。
Future<Directory> defaultLocalLibraryRoot() async {
  if (Platform.isAndroid) {
    final external = await getExternalStorageDirectory();
    if (external != null) return external;
  } else if (Platform.isIOS) {
    return getApplicationDocumentsDirectory();
  } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    try {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) return downloads;
    } catch (_) {
      // 某些平台/环境没有下载目录，退回 Documents。
    }
    return getApplicationDocumentsDirectory();
  }
  return getApplicationDocumentsDirectory();
}

/// 本地音乐库最终目录：自定义目录优先，否则「默认根目录 / PomeloMusic」。
Future<Directory> resolveLocalLibraryDirectory({String? customPath}) async {
  final trimmed = customPath?.trim() ?? '';
  if (trimmed.isNotEmpty) return Directory(trimmed);
  final root = await defaultLocalLibraryRoot();
  return Directory(
    '${root.path}${Platform.pathSeparator}$kLocalLibraryFolderName',
  );
}

/// 本地音乐库存储位置（null 表示使用平台默认目录）。
final localLibraryPathProvider =
    NotifierProvider<LocalLibraryPathNotifier, String?>(
      LocalLibraryPathNotifier.new,
    );

class LocalLibraryPathNotifier extends Notifier<String?> {
  @override
  String? build() {
    final raw = ref
        .watch(settingsStoreProvider)
        .read<String>(kLocalLibraryPathKey)
        ?.trim();
    return (raw == null || raw.isEmpty) ? null : raw;
  }

  /// 恢复默认位置并清掉持久化键（一键还原用）。
  Future<void> resetToDefault() async {
    state = null;
    await ref.read(settingsStoreProvider).removeKeys([kLocalLibraryPathKey]);
  }

  Future<void> set(String? path) async {
    final normalized = path?.trim();
    final next = (normalized == null || normalized.isEmpty) ? null : normalized;
    if (next == state) return;
    state = next;
    final store = ref.read(settingsStoreProvider);
    if (next == null) {
      await store.removeKeys([kLocalLibraryPathKey]);
    } else {
      await store.patch({kLocalLibraryPathKey: next});
    }
  }
}
