import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/settings_store.dart';
import '../domain/backup_manifest.dart';

/// WebDAV 非敏感配置：服务器地址、用户名、备份范围。
///
/// 密码是敏感信息，不入此模型，单独存于 [flutter_secure_storage]（见 backup_secrets）。
class BackupConfig {
  const BackupConfig({
    this.baseUrl = '',
    this.username = '',
    this.selectedSections = const {},
  });

  final String baseUrl;
  final String username;

  /// 勾选的备份范围（key 集合，见 [BackupSection]）。
  final Set<String> selectedSections;

  bool get isConfigured => baseUrl.trim().isNotEmpty && username.trim().isNotEmpty;

  /// 实际生效的备份范围（按默认勾选补齐：老配置没有 scope 时用默认）。
  Set<String> get effectiveSections {
    if (selectedSections.isEmpty) {
      return {
        for (final s in BackupSection.values)
          if (s.defaultSelected) s.key,
      };
    }
    return selectedSections;
  }

  BackupConfig copyWith({
    String? baseUrl,
    String? username,
    Set<String>? selectedSections,
  }) {
    return BackupConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      selectedSections: selectedSections ?? this.selectedSections,
    );
  }

  static const _key = 'webdav';

  /// 从 settings.json 读取（老版本无此字段时返回默认空配置）。
  static BackupConfig fromStore(SettingsStore store) {
    final raw = store.read<Map>('webdav');
    if (raw == null) return const BackupConfig();
    final map = raw.cast<dynamic, dynamic>();
    final scope = map['scope'];
    return BackupConfig(
      baseUrl: (map['baseUrl'] as String?) ?? '',
      username: (map['username'] as String?) ?? '',
      selectedSections: scope is Map
          ? {
              for (final e in scope.entries)
                if (e.value == true) '${e.key}',
            }
          : const {},
    );
  }

  /// 落盘到 settings.json（只存非敏感字段）。
  Future<void> persist(SettingsStore store) async {
    await store.patch({
      _key: {
        'baseUrl': baseUrl,
        'username': username,
        'scope': {
          for (final s in BackupSection.values)
            s.key: selectedSections.contains(s.key),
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
}

final backupConfigProvider =
    NotifierProvider<BackupConfigNotifier, BackupConfig>(
      BackupConfigNotifier.new,
    );
