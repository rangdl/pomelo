import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_repository.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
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
  late LibraryDatabase db;
  late BackupRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_restore_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    repo = BackupRepository(appVersion: '0.1.18+19', database: db);
  });

  tearDown(() async {
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  BackupBundle bundleWith(Map<String, dynamic> sections) =>
      BackupBundle.fromSections(sections, contains: sections.keys.toList());

  Future<dynamic> readBack(String relative) async {
    final f = File('${tmp.path}/$relative');
    if (!await f.exists()) return null;
    final raw = jsonDecode(await f.readAsString());
    return (raw as Map)['data'];
  }

  test('没有接到库时，库内 section 计入 failed，设置仍成功', () async {
    // 构造一个没有 database 的仓库：收藏/历史无法写入，应计入 failed。
    final noDb = BackupRepository(appVersion: '0.1.18+19');
    final result = await noDb.import(
      bundleWith({
        'history': [
          {'id': 'new'},
        ],
        'favorites': [
          {'id': 'x'},
        ],
        'settings': {'themeMode': 'dark'},
      }),
    );
    expect(result.written, contains('settings'));
    expect(result.failed, containsAll(['favorites', 'history']));
  });

  test('库内 section 正常写入时计入 written', () async {
    final result = await repo.import(
      bundleWith({
        'favorites': [
          {
            'id': 'x',
            'title': '歌',
            'artists': ['歌手'],
            'trackSources': [
              {'id': 'x', 'pluginId': 'pm.demo', 'sourceKey': 'kg'},
            ],
          },
        ],
      }),
    );
    expect(result.written, contains('favorites'));
    expect(result.failed, isEmpty);
  });

  test('恢复 settings 后 reload 让内存副本与磁盘一致，patch 不会覆盖恢复值', () async {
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
    await store.patch({
      'searchHistory': ['x'],
    });
    final onDisk = await readBack('settings.json') as Map;
    expect(onDisk['themeMode'], 'dark');
    expect(onDisk['searchHistory'], ['x']);
  });

  test('字体恢复失败时回滚能找回本地字体（快照不被写入流程删掉）', () async {
    final fontDir = Directory('${tmp.path}/fonts');
    await fontDir.create(recursive: true);
    final localFont = File('${fontDir.path}/local.ttf');
    await localFont.writeAsBytes([1, 2, 3, 4]);

    // name 指向一个已存在的目录 → 写入必失败（目录不能当文件写）。
    // 注意顺序：先建 local.ttf，再建同名目录占位。
    await Directory('${fontDir.path}/bad.ttf').create(recursive: true);

    final badEntry = BackupEntry(
      path: 'fonts/bad.ttf',
      section: BackupSection.font.key,
      bytes: [9, 9, 9],
    );
    final bundle = BackupBundle(
      manifest: BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: DateTime.now(),
        appVersion: '1',
        os: 'test',
        entries: [BackupManifestEntry.of(badEntry)],
      ),
      entries: [badEntry],
    );

    final result = await repo.import(bundle);
    expect(result.failed, contains('font'));

    // 回滚后本地字体必须还在，且内容未被破坏。
    expect(await localFont.exists(), isTrue);
    expect(await localFont.readAsBytes(), [1, 2, 3, 4]);
  });

  test('暂停写盘期间 patch 不落盘，结束后以磁盘为准且补写改动', () async {
    final store = await SettingsStore.open();
    await store.patch({'themeMode': 'light'});

    // 模拟恢复开始：磁盘被外部改为 dark。
    await File('${tmp.path}/settings.json').writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'data': {'themeMode': 'dark'},
      }),
    );

    store.suspendWrites();
    // 恢复期间用户切主题：只改内存，不能落盘覆盖恢复结果。
    await store.patch({'themeMode': 'light'});
    var onDisk = await readBack('settings.json') as Map;
    expect(onDisk['themeMode'], 'dark');

    // 恢复结束：以磁盘为准重建，并补写暂停期间的改动。
    await store.resumeAndReload();
    onDisk = await readBack('settings.json') as Map;
    expect(onDisk['themeMode'], 'light'); // 补写的是暂停期间用户的操作
  });
}
