import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

/// 插件列表损坏时的容错与保护。
///
/// 关键点：一条脏记录不能连累整批；整批都解析不出来时必须进入只读保护，
/// 否则下一次写操作会用空列表覆盖库，用户的插件就此消失。
///
/// 数据现在落在 `library.sqlite` 的 `plugins` 表（存整条 JSON payload），
/// 所以这里直接往内存库里塞坏 payload 来构造场景。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;

  setUp(() {
    db = LibraryDatabase.memory();
    PluginRepository.resetInstance();
    PluginRepository.attachDatabase(db);
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    await db.close();
  });

  /// 往库里塞一条记录；[enabled] 与 [position] 不影响本测试的判定。
  Future<void> seed(List<Map<String, dynamic>> payloads) async {
    for (final (index, payload) in payloads.indexed) {
      await db
          .into(db.plugins)
          .insert(
            PluginsCompanion.insert(
              id: '${payload['id']}',
              payload: jsonEncode(payload),
              enabled: const Value(true),
              position: Value(index),
            ),
          );
    }
  }

  Future<List<String>> readIds() async {
    final rows = await (db.select(
      db.plugins,
    )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
    return [for (final r in rows) r.id];
  }

  test('单条损坏记录被跳过，其余插件正常加载', () async {
    await seed([
      {'id': 'ok-1', 'name': '正常一', 'source': '// a', 'platform': 'p1'},
      // id 是数字：PluginRecord.fromJson 会抛 TypeError。
      {'id': 42, 'name': '坏记录'},
      {'id': 'ok-2', 'name': '正常二', 'source': '// b', 'platform': 'p2'},
    ]);

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((p) => p.id), ['ok-1', 'ok-2']);
    expect(repo.skippedRecords, 1);
    expect(repo.writeProtected, isFalse);
  });

  test('全部记录损坏时进入只读保护，写操作不覆盖库', () async {
    await seed([
      {'id': 1, 'name': '坏一'},
      {'id': 2, 'name': '坏二'},
    ]);

    final repo = await PluginRepository.open();
    expect(repo.plugins, isEmpty);
    expect(repo.writeProtected, isTrue);

    // 触发一次写操作（原本会把空列表写回库）。
    await repo.setEnabled('ghost', true);

    // 库内容必须原样保留。
    expect(await readIds(), ['1', '2']);
  });
}
