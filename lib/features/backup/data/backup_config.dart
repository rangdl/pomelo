import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/settings_store.dart';
import '../domain/backup_manifest.dart';

/// WebDAV 非敏感配置：服务器地址、用户名、备份范围、恢复范围。
///
/// 密码是敏感信息，不入此模型，单独存于 [flutter_secure_storage]（见 backup_secrets）。
class BackupConfig {
  const BackupConfig({
    this.baseUrl = '',
    this.username = '',
    this.selectedSections = const {},
    this.restoreSections = const {},
    this.includeCredentials = false,
  });

  final String baseUrl;
  final String username;

  /// 勾选的**备份**范围（key 集合，见 [BackupSection]）。
  final Set<String> selectedSections;

  /// 上次恢复时选定的**恢复**范围。
  ///
  /// 与 [selectedSections] 完全独立：备份通常固定（比如全备），恢复却常常
  /// 只想挑其中一两项（「这次只恢复设置」）。两者混用会让用户为了恢复一项
  /// 而先改备份配置，改完还得改回来。
  final Set<String> restoreSections;

  /// 是否把插件登录凭证一并写入备份包。
  ///
  /// 默认关闭：备份通常传往第三方 WebDAV，凭证不该默认离开本机。
  /// 用户明确开启后才包含（见设置页的说明与二次确认）。
  final bool includeCredentials;

  bool get isConfigured =>
      baseUrl.trim().isNotEmpty && username.trim().isNotEmpty;

  /// 实际生效的备份范围（按默认勾选补齐，并强制联动媒体库）。
  Set<String> get effectiveSections {
    final base = selectedSections.isEmpty
        ? {
            for (final s in BackupSection.values)
              if (s.defaultSelected) s.key,
          }
        : {...selectedSections};
    final needsLibrary = BackupSection.requiresLibrary.any(
      (s) => base.contains(s.key),
    );
    if (needsLibrary) base.add(BackupSection.library.key);
    return base;
  }

  /// 实际生效的恢复范围（未设置过时按默认勾选）。
  ///
  /// 调用方还需与「备份包内实际包含的项」求交集——包里没有的项勾了也恢复
  /// 不了，那一步由恢复流程负责。
  Set<String> get effectiveRestoreSections {
    final base = restoreSections.isEmpty
        ? {
            for (final s in BackupSection.values)
              if (s.defaultSelected) s.key,
          }
        : {...restoreSections};
    final needsLibrary = BackupSection.requiresLibrary.any(
      (s) => base.contains(s.key),
    );
    if (needsLibrary) base.add(BackupSection.library.key);
    return base;
  }

  BackupConfig copyWith({
    String? baseUrl,
    String? username,
    Set<String>? selectedSections,
    Set<String>? restoreSections,
    bool? includeCredentials,
  }) {
    return BackupConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      selectedSections: selectedSections ?? this.selectedSections,
      restoreSections: restoreSections ?? this.restoreSections,
      includeCredentials: includeCredentials ?? this.includeCredentials,
    );
  }

  static const _key = 'webdav';

  /// 从 settings.json 读取（老版本无此字段时返回默认空配置）。
  static BackupConfig fromStore(SettingsStore store) {
    final raw = store.read<Map>('webdav');
    if (raw == null) return const BackupConfig();
    final map = raw.cast<dynamic, dynamic>();
    final scope = map['scope'];
    final restoreScope = map['restoreScope'];
    return BackupConfig(
      baseUrl: (map['baseUrl'] as String?) ?? '',
      username: (map['username'] as String?) ?? '',
      selectedSections: scope is Map
          ? {
              for (final e in scope.entries)
                if (e.value == true) '${e.key}',
            }
          : const {},
      // 老配置没有这个字段：留空，由 effectiveRestoreSections 走默认。
      restoreSections: restoreScope is Map
          ? {
              for (final e in restoreScope.entries)
                if (e.value == true) '${e.key}',
            }
          : const {},
      // 老配置没有这个字段：默认不包含凭证（安全默认）。
      includeCredentials: map['includeCredentials'] == true,
    );
  }

  /// 落盘到 settings.json（只存非敏感字段）。
  Future<void> persist(SettingsStore store) async {
    await store.patch({
      _key: {
        'baseUrl': baseUrl,
        'username': username,
        'includeCredentials': includeCredentials,
        'scope': {
          for (final s in BackupSection.values)
            s.key: selectedSections.contains(s.key),
        },
        'restoreScope': {
          for (final s in BackupSection.values)
            s.key: restoreSections.contains(s.key),
        },
      },
    });
  }
}

/// 启动时由 main() 注入已保存的配置。
final backupConfigInitializerProvider = Provider<BackupConfig>(
  (ref) => const BackupConfig(),
);

class BackupConfigNotifier extends Notifier<BackupConfig> {
  @override
  BackupConfig build() => ref.watch(backupConfigInitializerProvider);

  Future<void> update(BackupConfig config) async {
    state = config;
    await config.persist(ref.read(settingsStoreProvider));
  }

  /// 仅切换某个备份范围勾选。
  Future<void> toggleSection(BackupSection section, bool selected) async {
    final next = {...state.effectiveSections};
    if (selected) {
      next.add(section.key);
    } else {
      next.remove(section.key);
    }
    await update(state.copyWith(selectedSections: next));
  }

  /// 记住本次恢复范围（恢复弹层确认后调用）。
  ///
  /// 与备份范围分开存：**恢复范围不该因为改了备份范围而变**。
  /// 收藏/历史/队列勾选时同样强制补上媒体库，保证落盘的 restoreScope
  /// 与真正执行的范围一致。
  Future<void> setRestoreSections(Set<String> sections) async {
    final next = {...sections};
    final needsLibrary = BackupSection.requiresLibrary.any(
      (s) => next.contains(s.key),
    );
    if (needsLibrary) next.add(BackupSection.library.key);
    await update(state.copyWith(restoreSections: next));
  }

  /// 切换「备份包是否包含插件登录凭证」。
  Future<void> setIncludeCredentials(bool include) async {
    await update(state.copyWith(includeCredentials: include));
  }
}

final backupConfigProvider =
    NotifierProvider<BackupConfigNotifier, BackupConfig>(
      BackupConfigNotifier.new,
    );
