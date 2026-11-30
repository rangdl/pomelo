import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/shared/settings/settings_store.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late BackupRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_restore_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    repo = BackupRepository(appVersion: '0.1.18+19');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  BackupBundle bundleWith(Map<String, dynamic> sections) => BackupBundle(
    manifest: BackupManifest(
      format: BackupBundle.currentFormat,
      createdAt: DateTime.now(),
      appVersion: '1',
      os: 'test',
      contains: sections.keys.toList(),
    ),
    sections: sections,
  );

  Future<dynamic> readBack(String relative) async {
    final f = File('${tmp.path}/$relative');
    if (!await f.exists()) return null;
    final raw = jsonDecode(await f.readAsString());
    return (raw as Map)['data'];
  }

  test('写入失败的 section 计入 failed，成功的计入 written', () async {
    // favorites.json 建成目录 → 写入必失败。
    await Directory('${tmp.path}/favorites.json').create(recursive: true);
    final result = await repo.import(
      bundleWith({
        'history': [
          {'id': 'new'},
        ],
        'favorites': [
          {'id': 'x'},
        ],
      }),
    );
    expect(result.written, contains('history'));
    expect(result.failed, contains('favorites'));
  });

  test('恢复 settings 后 reload 让内存副本与磁盘一致，patch 不会覆盖恢复值',
      () async {
    // 先写入一份本地 settings（模拟运行中的状态）。
    final store = await SettingsStore.open();
    await store.patch({'themeMode': 'light'});

    // 恢复一份 themeMode=dark 的备份。
    final result = await repo.import(
      bundleWith({
        'settings': {'themeMode': 'dark'},
      }),
    );
    expect(result.written, contains('settings'));

    // 模拟恢复后的做法：reload 内存副本。
    await store.reload();
    expect(store.read<String>('themeMode'), 'dark');

    // 之后任一 patch 都不应把旧值（light）写回覆盖恢复值。
    await store.patch({'searchHistory': ['x']});
    final onDisk = await readBack('settings.json') as Map;
    expect(onDisk['themeMode'], 'dark');
    expect(onDisk['searchHistory'], ['x']);
  });
}
