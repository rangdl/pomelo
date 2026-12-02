import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

/// 插件列表损坏时的容错与保护。
///
/// 关键点：一条脏记录不能连累整批；整批都解析不出来时必须进入只读保护，
/// 否则下一次写操作会用空列表覆盖磁盘，用户的插件就此消失。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_plugin_corrupt');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    PluginRepository.resetInstance();
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  File pluginsFile() => File('${tmp.path}/plugins/plugins.json');

  Future<void> seed(List<dynamic> records) async {
    final f = pluginsFile();
    await f.parent.create(recursive: true);
    await f.writeAsString(jsonEncode({'schemaVersion': 1, 'data': records}));
  }

  Future<List<dynamic>> readRaw() async {
    final raw = jsonDecode(await pluginsFile().readAsString()) as Map;
    return raw['data'] as List;
  }

  test('单条损坏记录被跳过，其余插件正常加载', () async {
    await seed([
      {'id': 'ok-1', 'name': '正常一', 'source': '// a', 'platform': 'p1'},
      // id 不是字符串：PluginRecord.fromJson 会抛 TypeError。
      {'id': 42, 'name': '坏记录'},
      {'id': 'ok-2', 'name': '正常二', 'source': '// b', 'platform': 'p2'},
    ]);

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((p) => p.id), ['ok-1', 'ok-2']);
    expect(repo.skippedRecords, 1);
    expect(repo.writeProtected, isFalse);
  });

  test('全部记录损坏时进入只读保护，写操作不覆盖磁盘', () async {
    final broken = [
      {'id': 1, 'name': '坏一'},
      {'id': 2, 'name': '坏二'},
    ];
    await seed(broken);

    final repo = await PluginRepository.open();
    expect(repo.plugins, isEmpty);
    expect(repo.writeProtected, isTrue);

    // 触发一次写操作（原本会把空列表写回磁盘）。
    await repo.setEnabled('ghost', true);

    // 磁盘内容必须原样保留。
    final raw = await readRaw();
    expect(raw.length, 2);
    expect(raw.first['name'], '坏一');
  });
}
