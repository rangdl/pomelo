import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

/// 插件登录凭证的「备份 → 恢复」闭环。
///
/// 这一条曾经整条断掉：插件运行时把凭证写进 `plugins.json`，而备份却从
/// SQLite 的 `plugins` 表导出，那张表只在迁移时被写过一次。结果是**开着**
/// 「备份包含插件登录凭证」也导不出一份凭证——换端恢复后插件等于没登录。
///
/// 现在两边共用一份库表，这里钉住导出侧的行为（关掉开关必须剔除凭证）。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 只含插件段的备份包。
BackupBundle bundleWithPlugins(List<Map<String, dynamic>> plugins) =>
    BackupBundle(
      manifest: BackupManifest(
        format: BackupBundle.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        contains: const ['plugins'],
      ),
      sections: {'plugins': plugins},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late LibraryDatabase db;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('pomelo_plugin_cred');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    PluginRepository.attachDatabase(db);
    PluginRepository.resetInstance();
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    await db.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  /// 写一份旧 `plugins.json`，模拟「已安装并登录」的插件。
  Future<void> seedLegacyPluginFile() async {
    final file = File('${tmp.path}/plugins/plugins.json');
    await file.parent.create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'data': [
          {
            'id': 'pm:demo',
            'name': '演示插件',
            'platform': 'demo',
            'version': '1.0.0',
            'source': '// js',
            'auth': {
              'credentials': {'token': 'secret-token'},
              'profile': {'nickname': 'me'},
            },
          },
        ],
      }),
    );
  }

  test('开着「包含登录凭证」时，备份里能拿到运行时写入的凭证', () async {
    await seedLegacyPluginFile();
    final realRepo = await PluginRepository.open();
    expect(realRepo.plugins, hasLength(1));

    final backup = BackupRepository(appVersion: '0.0.0+0', database: db);
    final bundle = await backup.export({'plugins'}, includeCredentials: true);

    final plugins = bundle.sections['plugins'] as List;
    expect(plugins, hasLength(1));
    final record = plugins.single as Map;
    expect((record['auth'] as Map)['credentials'], {'token': 'secret-token'});
    expect(utf8.decode(bundle.encode()), contains('secret-token'));
  });

  test('关掉开关时凭证被剔除，其余插件配置照常备份', () async {
    await seedLegacyPluginFile();
    await PluginRepository.open();

    final backup = BackupRepository(appVersion: '0.0.0+0', database: db);
    final bundle = await backup.export({'plugins'});

    final record = (bundle.sections['plugins'] as List).single as Map;
    expect(record['auth'], isNull);
    expect(record['name'], '演示插件');
    // 整个包里不应出现凭据内容。
    expect(utf8.decode(bundle.encode()), isNot(contains('secret-token')));
  });

  test('恢复带凭证的备份后，插件仓库能读到登录态', () async {
    final backup = BackupRepository(appVersion: '0.0.0+0', database: db);
    final result = await backup.import(
      bundleWithPlugins([
        {
          'id': 'pm:demo',
          'name': '演示插件',
          'source': '// js',
          'auth': {
            'credentials': {'token': 'restored-token'},
            'profile': {'nickname': 'me'},
          },
        },
      ]),
    );
    expect(result.failed, isEmpty);
    expect(result.written, contains('plugins'));

    // 恢复写的是库表，插件仓库重新 open 后必须读到同一份。
    PluginRepository.resetInstance();
    final repo = await PluginRepository.open();
    expect(repo.plugins, hasLength(1));
    expect(repo.plugins.single.authCredentials, {'token': 'restored-token'});
  });
}
